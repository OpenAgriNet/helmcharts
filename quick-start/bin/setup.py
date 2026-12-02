#!/usr/bin/env python3
"""Prepare the stack, one step at a time.

    python3 bin/setup.py keys                    generate keys/keys.json
    python3 bin/setup.py register-network        our own entry in the registry
    python3 bin/setup.py register-provider NAME  one upstream and what it answers
    python3 bin/setup.py configure-adapter       render the adapter configs

Four commands rather than one run, because all four CREATE BY DEFAULT: a row
that already exists is left alone, never overwritten, so a re-run is a no-op.

A wrong value is corrected by register-provider --update, which PUTs the row
back from .env and prints every field that moved. Correcting one provider at a
time is why the command takes a provider rather than doing the network.

    make register-provider PROVIDER=mausamgram UPDATE=1

Update is opt-in because these rows are read by the adapters at request time,
and because a row may have been corrected by hand -- --update puts .env back in
charge of it. register-network has no update: rewriting a key row gives it a
new osid, and every signature made with the old id stops verifying.

An id that was deleted still cannot be reused: delete is soft and keeps the
unique index.

WHAT EACH ONE WRITES

    keys               one ed25519 keypair for signing and one x25519 for
                       encryption, into keys/keys.json. The private halves
                       never leave this machine.
    register-network   1 node -- the network itself, BECKN_NETWORK_ID, shared
                       by all three adapters, carrying the public half.
    register-provider  1 upstream (the API this deployment calls -- it signs
                       nothing, so no role and no keys), 1 ProviderSchema row
                       binding it to a capability with the method, path and
                       mapping URL, and 1 SchemaRegistry row saying what that
                       capability MEANS. The schema row is per capability, not
                       per provider, so a second provider of one capability
                       shares it.
    configure-adapter  reads the bindings back OUT of the registry and renders
                       config/adapters/{multi-adapter,single-adapter}/*.yaml
                       from the .tmpl files beside them. A provider that was
                       never registered gets no block and answers nothing.

The binding keys are the load-bearing part. A provider step answers only when
the key it was configured with matches the one built from the incoming payload
-- and configure-adapter takes them from the registry rows themselves, so the
two cannot disagree.

The registry has no route through the gateway and publishes on loopback only,
which is why these writes live here rather than in a Postman request.

Safe to re-run. Keys are generated once and reused; a participant, binding or
schema already present is left alone rather than recreated.

Needs python3 and the cryptography package:

    pip install cryptography
"""
import base64, json, os, pathlib, sys, time, urllib.error, urllib.parse, urllib.request

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives import serialization as ser

ROOT = pathlib.Path(__file__).resolve().parent.parent
KEYS = ROOT / "keys" / "keys.json"
ADAPTERS = ROOT / "config" / "adapters"


def load_dotenv():
    """Read .env into the environment.

    Nothing sources .env before this runs -- the make targets shell straight
    out to python3 -- and a real environment variable wins so a one-off
    override still works:

        REGISTRY_PORT=9081 python3 bin/setup.py register-network
    """
    path = ROOT / ".env"
    if not path.exists():
        sys.exit("setup: no .env -- copy .env.example to .env first")
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, value = line.split("=", 1)
        os.environ.setdefault(name.strip(), value.strip())


def env(name, default=None):
    v = os.environ.get(name, default)
    if v is None:
        sys.exit(f"setup: {name} is not set -- is it missing from .env?")
    if is_placeholder(v):
        sys.exit(f"setup: {name} is still the .env.example placeholder {v!r}.\n"
                 f"{PLACEHOLDER_WHY}")
    return v


def is_placeholder(value):
    """True for a value still in .env.example's `<describe it here>` form.

    Every placeholder in the template is angle-bracketed, and no real base URL,
    path, credential or id can be -- so this is an exact test rather than a
    guess."""
    v = value.strip()
    return v.startswith("<") and v.endswith(">")


PLACEHOLDER_WHY = """\
  Fill it in in .env, then re-run. Nothing has been written yet.

  Refused rather than passed through: these commands create only, so a
  placeholder written now is not corrected by re-running."""


# Every provider this stack can serve, keyed by the name register-provider
# takes. method is the provider's contract: some answer a GET, some a POST.
PROVIDERS = {
    "mausamgram": {
        "prefix": "MAUSAMGRAM", "name": "IMD Mausamgram NWP",
        "capability_name": "Weather Observation", "version": "v0.1",
        "method": "GET", "default_path": "/get-daily",
        "needs": ["MAUSAMGRAM_AUTH"],
    },
    "agmarknet": {
        "prefix": "AGMARKNET", "name": "Agmarknet Vistaar",
        "capability_name": "Mandi Price", "version": "v0.1",
        "method": "GET", "default_path": "/v1/fetch-agmarknet-vistaar",
        "needs": ["AGMARKNET_TOKEN_URL", "AGMARKNET_ACCESS_NAME",
                  "AGMARKNET_PASSWORD"],
    },
    "vistaar": {
        "prefix": "VISTAAR", "name": "Bharat Vistaar knowledge retrieval",
        "capability_name": "Knowledge Advisory", "version": "v0.1",
        "method": "POST", "default_path": None,
        "needs": ["VISTAAR_TOKEN_URL", "VISTAAR_CLIENT_ID",
                  "VISTAAR_CLIENT_SECRET"],
    },
    # The stock call only. Crop and district codes come from the published
    # catalog, so SATHI's master API is not called.
    "sathi": {
        "prefix": "SATHI", "name": "SATHI seed availability",
        "capability_name": "Agriculture Resource", "version": "v0.2",
        "method": "POST", "default_path": "/inv-apis2/stock/getSeedAvailability",
        "needs": ["SATHI_API_KEY"],
    },
    "shc": {
        "prefix": "SHC", "name": "Soil Health Card reports",
        "capability_name": "Agriculture Resource", "version": "v0.2",
        "method": "POST", "default_path": "/",
        "needs": ["SHC_TOKEN_URL", "SHC_REFRESH_TOKEN"],
        # SHC takes 15-26s per report query. A retry would only double the wait.
        "timeout_ms": 60000, "retries": 0,
    },
    "pocra": {
        "prefix": "POCRA", "name": "POCRA agriculture facilities",
        "capability_name": "Agriculture Facility", "version": "v0.1",
        "method": "POST", "default_path": None,
        "needs": [],
    },
    # Two capabilities on two hosts, each answering several actions. Each names
    # its own pack, because a capability code with no schema row resolves to no
    # pack and the binding then answers nothing.
    "pmkisan": {
        "prefix": "PMKISAN", "name": "PM-KISAN",
        "needs": ["PMKISAN_BASE_URL", "PMKISAN_CHATBOT_BASE_URL"],
        "capabilities": (
            ("openagrinet:Grievance", "Grievance", "v0.2", None, (
                ("init", "/ChatbotOTP", "pm-kisan/grievance/v0.2/mappings/init.yaml", 20000, 0),
                ("support", "/LodgeGrievance", "pm-kisan/grievance/v0.2/mappings/support.yaml", 30000, 0),
                ("status", "/GrievanceStatusCheck", "pm-kisan/grievance/v0.2/mappings/status.yaml", 30000, 2))),
            ("openagrinet:SchemeApplication", "Scheme Application", "v0.2",
             "PMKISAN_CHATBOT_BASE_URL", (
                ("init", "/ChatbotOTP", "pm-kisan/application/v0.2/mappings/init.yaml", 20000, 0),
                ("status", "/ChatbotUserDetails", "pm-kisan/application/v0.2/mappings/status.yaml", 30000, 0))),
        ),
    },
    # Two capabilities on one host and a login to get a token first. Shares
    # the Grievance step with PM-KISAN.
    #
    # The insurance capability answers FOUR actions on ONE binding, which is
    # why the actions are the ones they are. Policy status and claim status
    # are both openagrinet:SchemeApplication, so the capability code cannot
    # tell them apart and the ACTION has to: status reads policies, select
    # reads claims. init sends the OTP and confirm answers it, for the same
    # reason -- one binding, one entry per action name.
    "pmfby": {
        "prefix": "PMFBY", "name": "PMFBY",
        # Two logins, not one: FGMS for /krphapi/FGMS/* and NIC for the
        # insurance and OTP endpoints. The NIC half authenticates as a
        # registered farmer, so it needs that farmer's mobile and password
        # beside the OTP password the endpoints check as a second header.
        "needs": ["PMFBY_BASE_URL", "PMFBY_TOKEN_URL",
                  "PMFBY_ACCESS_UID", "PMFBY_ACCESS_PWD",
                  "PMFBY_NIC_TOKEN_URL", "PMFBY_MOBILE",
                  "PMFBY_PASSWORD", "PMFBY_OTP_PASSWORD"],
        "capabilities": (
            ("openagrinet:Grievance", "Grievance", "v0.2", None, (
                # The OTP exchange the grievance flow used to run against the v1
                # BAP. Same two NIC endpoints the insurance capability calls --
                # one host, one verification -- reached here under Grievance so
                # the gate lives in the network rather than in the tool.
                # Never retried: a retry sends a second OTP and invalidates the
                # first, so the farmer reads one code and types another.
                ("init", "/api/v1/services/nic/getOtp",
                 "pmfby/grievance/v0.2/mappings/init.yaml", 20000, 0),
                # Never retried either: the OTP is single-use, so a retry spends
                # it and the farmer's own answer is then refused.
                ("confirm", "/api/v1/services/nic/verifyMobile",
                 "pmfby/grievance/v0.2/mappings/confirm.yaml", 20000, 0),
                # A retried filing opens a second ticket, so support never retries.
                ("support", "/krphapi/FGMS/AddKRPHNCIPGrievenceSupportTicket",
                 "pmfby/grievance/v0.2/mappings/support.yaml", 30000, 0),
                ("status", "/krphapi/FGMS/GetGrievenceTicketsStatus",
                 "pmfby/grievance/v0.2/mappings/status.yaml", 30000, 2))),
            ("openagrinet:SchemeApplication", "Scheme Application", "v0.2", None, (
                # Never retried: a retry would send a second OTP.
                ("init", "/api/v1/services/nic/getOtp",
                 "pmfby/insurance/v0.2/mappings/init.yaml", 20000, 0),
                # Never retried either: the OTP is single-use, so a retry
                # spends it and the farmer's own answer is then refused.
                ("confirm", "/api/v1/services/nic/verifyMobile",
                 "pmfby/insurance/v0.2/mappings/confirm.yaml", 20000, 0),
                ("status", "/api/v1/policy/policy/farmerpolicylist",
                 "pmfby/insurance/v0.2/mappings/status.yaml", 30000, 2, "GET"),
                ("select", "/api/v1/claims/claims/claimSearchReport",
                 "pmfby/insurance/v0.2/mappings/select.yaml", 30000, 2, "GET"))),
        ),
    },
    # Two capabilities on one host, sharing one verification. init sends the
    # OTP and, called again with the farmer's answer, buys the session both
    # capabilities then spend -- so both are in the Grievance step, where a
    # binding can name another. The two reads are GETs.
    "aif": {
        "prefix": "AIF", "name": "Agriculture Infrastructure Fund",
        "needs": ["AIF_BASE_URL", "AIF_API_KEY"],
        "capabilities": (
            ("openagrinet:SchemeApplication", "Scheme Application", "v0.2", None, (
                # One endpoint for both halves of the OTP exchange, as AIF has
                # it. Never retried: a retry would send a second OTP.
                ("init", "/validate_beneficiaries/", "aif/loan/v0.2/mappings/init.yaml", 20000, 0),
                ("status", "/Status", "aif/loan/v0.2/mappings/status.yaml", 30000, 2, "GET", True))),
            # Reading only: AIF publishes no call that files a ticket.
            ("openagrinet:Grievance", "Grievance", "v0.2", None, (
                ("status", "/support-tickets", "aif/tickets/v0.2/mappings/status.yaml", 30000, 2, "GET", True),)),
        ),
    },
    # One capability, one host, a form login for the token, and every body
    # sealed. Two actions rather than three: KCC has no verify endpoint, so
    # the OTP is answered on the SAME call that reads the applications, and a
    # wrong OTP is refused there.
    "gfr": {
        "prefix": "GFR", "name": "GFR fertilizer recommendation",
        "needs": ["GFR_BASE_URL", "GFR_TOKEN_URL", "GFR_REFRESH_TOKEN"],
        "capabilities": (
            # The soil test takes SHC 15-26s; a retry would only double the wait.
            ("openagrinet:AgricultureResource", "Agriculture Resource", "v0.2", None, (
                ("select", "/", "gfr/soil-report/v0.2/mappings/select.yaml", 60000, 0),)),
            ("openagrinet:AgricultureAdvisory", "Agriculture Advisory", "v0.2", None, (
                ("select", "/", "gfr/advice/v0.2/mappings/select.yaml", 15000, 2),)),
        ),
    },
    "smam": {
        "prefix": "SMAM", "name": "SMAM benefit status",
        "needs": ["SMAM_BASE_URL", "SMAM_TOKEN"],
        "capabilities": (
            # A read, so it is safe to retry.
            ("openagrinet:SchemeApplication", "Scheme Application", "v0.2", None, (
                ("status", "/api/BeneficiaryService/GetApplicationStatusByAI", "smam/benefit-status/v0.2/mappings/status.yaml", 30000, 2),)),
        ),
    },
    "kcc": {
        "prefix": "KCC", "name": "Kisan Credit Card",
        "needs": ["KCC_BASE_URL", "KCC_TOKEN_URL", "KCC_ENTITY_TYPE",
                  "KCC_USER_ID", "KCC_PASSWORD", "KCC_ENCRYPTION_KEY"],
        "capabilities": (
            ("openagrinet:SchemeApplication", "Scheme Application", "v0.2", None, (
                # Never retried: a retry sends the farmer a second SMS.
                ("init", "/auth/requestOtp", "kcc/loan/v0.2/mappings/init.yaml", 20000, 0),
                # Retried twice: KCC checks the OTP against the requestID
                # rather than spending it, so asking again asks the same
                # question rather than a different one.
                ("status", "/bharatVistaar/krishika/applicationStatus",
                 "kcc/loan/v0.2/mappings/status.yaml", 30000, 2))),
        ),
    },
    # One capability, five actions: KHC spends one endpoint per step -- send
    # the OTP, answer it, file, ask for a status OTP, answer it and read.
    # The seven reference lists are read directly, like mandi's master data.
    "khc": {
        "prefix": "KHC", "name": "Kisan Help Center",
        "needs": ["KHC_BASE_URL", "KHC_AUTH_HEADER"],
        "capabilities": (
            ("openagrinet:Grievance", "Grievance", "v0.2", None, (
                # Never retried: a second send invalidates the first code, so
                # the farmer reads one and types another.
                ("init", "/auth/send-otp", "khc/tickets/v0.2/mappings/init.yaml", 20000, 0),
                # Never retried either: the OTP is single-use.
                ("confirm", "/auth/verify-otp", "khc/tickets/v0.2/mappings/confirm.yaml", 20000, 0),
                # Never retried: a retried filing opens a second grievance on a
                # real desk, under a real farmer's name.
                ("support", "/v1/state/grievances",
                 "khc/tickets/v0.2/mappings/support.yaml", 30000, 0),
                # select's grievance number rides the query string under the
                # mapping's _query key; in the body it answers 400. Never
                # retried -- a second send invalidates the first code.
                # The ungated GET /v1/state/grievances/status is left unrouted
                # on purpose: it reads a grievance on a number alone.
                ("select", "/v1/state/grievances/check-status",
                 "khc/tickets/v0.2/mappings/select.yaml", 20000, 0),
                ("status", "/v1/state/grievances/verify-otp",
                 "khc/tickets/v0.2/mappings/status.yaml", 20000, 0))),
        ),
    },
}


def network_requirements():
    return ["BECKN_NETWORK_ID", "NETWORK_BASE_URL"]


def provider_requirements(name):
    """What this provider needs filled in before anything is written. Its
    credential variables are here too, so a placeholder is caught before the row."""
    provider = PROVIDERS[name]
    # A provider carrying several capabilities names its own paths and
    # mappings in the table above, so it asks for the folder, not one URL.
    if provider.get("capabilities"):
        return [f"{provider['prefix']}_{s}" for s in
                ("PARTICIPANT_ID", "MAPPING_BASE_URL")] + provider["needs"]
    keys = [f"{provider['prefix']}_{s}" for s in
            ("PARTICIPANT_ID", "CAPABILITY", "BASE_URL", "MAPPING_URL")]
    if provider["default_path"] is None:
        keys.append(f"{provider['prefix']}_PATH")
    return keys + provider["needs"]


def require(keys):
    """Refuse to touch the registry while any of these is unfilled."""
    missing = [k for k in keys if os.environ.get(k) is None]
    unfilled = [k for k in keys
                if os.environ.get(k) is not None
                and is_placeholder(os.environ[k])]
    if not missing and not unfilled:
        return
    lines = ["setup: .env is not ready, so nothing was written.\n"]
    if unfilled:
        lines.append("  Still the .env.example placeholder:")
        lines += [f"    {k}={os.environ[k]}" for k in unfilled]
    if missing:
        lines.append("  Absent from .env entirely:")
        lines += [f"    {k}" for k in missing]
    lines.append(PLACEHOLDER_WHY)
    sys.exit("\n".join(lines))


# --------------------------------------------------------------------- keys

def b64(raw):
    return base64.b64encode(raw).decode()


def ed25519_pair():
    k = Ed25519PrivateKey.generate()
    return (b64(k.private_bytes(ser.Encoding.Raw, ser.PrivateFormat.Raw, ser.NoEncryption())),
            b64(k.public_key().public_bytes(ser.Encoding.Raw, ser.PublicFormat.Raw)))


def x25519_pair():
    k = X25519PrivateKey.generate()
    return (b64(k.private_bytes(ser.Encoding.Raw, ser.PrivateFormat.Raw, ser.NoEncryption())),
            b64(k.public_key().public_bytes(ser.Encoding.Raw, ser.PublicFormat.Raw)))


def load_or_generate_keys():
    """The network's one identity. Keys persist across runs."""
    participant = env("BECKN_NETWORK_ID")

    if KEYS.exists():
        print("keys: reusing keys/keys.json")
        identity = json.loads(KEYS.read_text())
        # The keypair persists; the id is read from .env each run. register-network
        # creates only, so changing the id seeds a NEW participant rather than
        # editing one -- and the same keypair moving to the new id is what makes
        # that a rename rather than a rekey.
        if identity["participantId"] != participant:
            print(f"  id is now {participant}, keeping the keypair")
            identity["participantId"] = participant
        KEYS.write_text(json.dumps(identity, indent=2))
        return identity

    print("keys: generating")
    sign_private, sign_public = ed25519_pair()
    encr_private, encr_public = x25519_pair()
    identity = {"participantId": participant,
                "signingPrivate": sign_private, "signingPublic": sign_public,
                "encrPrivate": encr_private, "encrPublic": encr_public}
    KEYS.parent.mkdir(exist_ok=True)
    KEYS.write_text(json.dumps(identity, indent=2))
    KEYS.chmod(0o600)
    return identity


# ----------------------------------------------------------------- registry

def registry_url():
    return f"http://localhost:{env('REGISTRY_PORT', '8081')}"


def write(method, path, payload, refused):
    req = urllib.request.Request(f"{registry_url()}/api/v1/{path}", method=method,
                                 data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        # The registry answers a rejected write with a JSON envelope, but not
        # always: a 401 comes back with an empty body. Decoding blindly turns
        # that into a JSONDecodeError traceback that says nothing about what
        # went wrong, so report the status instead.
        raw = e.read()
        try:
            return json.loads(raw)
        except ValueError:
            detail = raw.decode(errors="replace").strip()[:200] or "(empty body)"
            sys.exit(f"setup: the registry refused {refused} -- HTTP {e.code}: {detail}")


def post(entity, payload):
    # No {"EntityName": {...}} wrapper: this registry takes the record itself,
    # and a wrapper comes back as "extraneous key [...] is not permitted".
    return write("POST", entity, payload, "a write")


def put(entity, osid, payload):
    # Whole-record: the registry has no merge, so a field left out is cleared.
    return write("PUT", f"{entity}/{osid}", payload, "an update")


def without_os_fields(value):
    """The record as it can be written back. A read carries osid, osOwner and
    osCreatedAt at every level, and a PUT that includes them is refused."""
    if isinstance(value, dict):
        return {k: without_os_fields(v) for k, v in value.items()
                if not k.startswith("os")}
    if isinstance(value, list):
        return [without_os_fields(v) for v in value]
    return value


def search(entity, filters):
    req = urllib.request.Request(f"{registry_url()}/api/v1/{entity}/search", method="POST",
                                 data=json.dumps({"filters": filters}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r).get("data", [])


def wait_for_registry():
    for _ in range(60):
        try:
            search("Participant", {})
            return
        except Exception:
            time.sleep(2)
    sys.exit("setup: the registry did not come up -- check `docker compose ps`\n"
             "  and that REGISTRY_PORT in .env matches the published port")


def signing_key_block(public_key):
    """The published half of the signing keypair.

    Bare base64, with no encoding label in front of it: what a verifier hands
    to a base64 decoder is the value as published, and a label left on fails
    every verification with a decode error pointing nowhere near the registry.

    No key id of our own: a sender names the entry's osid. No use either -- alg
    carries the purpose, ed25519 signs."""
    return [{"alg": "ed25519", "key": public_key, "status": "active",
             "validFrom": "2026-01-01T00:00:00Z", "validUntil": "2030-01-01T00:00:00Z"}]


def node(participant_id, name, role, base_url, public_key):
    """A participant that speaks Beckn. baseUrl is the address we publish, so
    it comes from .env -- see docs/adr/0005-filling-the-registry.md."""
    return {"participantId": participant_id, "name": name, "type": "node",
            "status": "active", "baseUrl": base_url,
            "role": role, "keys": signing_key_block(public_key)}


def upstream(participant_id, name, base_url):
    """An ordinary API the provider adapter calls.

    No role and no keys: it has never heard of Beckn, so it signs nothing and
    nothing verifies it. Both are permitted by the schema but neither is read --
    a signature is checked against the node identity that signed it.

    No credential either. The adapter presents one from its own config, naming
    the environment variable it comes from, so nothing secret is held here."""
    return {"participantId": participant_id, "name": name, "type": "upstream",
            "status": "active", "baseUrl": base_url}


def created(result, what, verb="created"):
    """Report a write, and stop on one the registry refused.

    A refusal leaves the row absent or still wrong rather than corrected -- and
    the first symptom further on is a crawl that collects nothing."""
    params = result.get("params", {}) if isinstance(result, dict) else {}
    if params.get("status") != "SUCCESSFUL":
        sys.exit(f"setup: the registry refused {what}: "
                 f"{params.get('errmsg', result)}\n"
                 f"  Nothing after this point was written.")
    print(f"  {what}: {verb}")


# Set by `register-provider --update`. Every ensure_* below reads it.
UPDATE = False


def summarise(value):
    """One field change on one line, because a whole action object printed in
    full buries the single field that moved."""
    text = value if isinstance(value, str) else json.dumps(value)
    return text if len(text) <= 110 else text[:107] + "..."


def changes(stored, row):
    """Every field of row that differs from the stored record, as (name, old,
    new). Actions are matched by action name rather than list position, so a
    registry that hands them back in another order is not a change."""
    found = []
    for key, new in row.items():
        old = without_os_fields(stored.get(key))
        if old == new:
            continue
        if key == "actions" and isinstance(old, list) and isinstance(new, list):
            found.extend(action_changes(old, new))
        else:
            found.append((key, old, new))
    return found


def action_changes(old, new):
    stored = {a.get("action"): a for a in old if isinstance(a, dict)}
    found = []
    for action in new:
        before = stored.pop(action.get("action"), None)
        if before is None:
            found.append((f"actions[{action.get('action')}]", None, action))
            continue
        found.extend((f"actions[{action.get('action')}].{field}",
                      before.get(field), value)
                     for field, value in action.items()
                     if before.get(field) != value)
    found.extend((f"actions[{name}]", "present", "removed") for name in stored)
    return found


def ensure_row(entity, filters, row, what):
    """Create the row, or with --update correct the one already there."""
    found = search(entity, filters)
    if not found:
        created(post(entity, row), what)
        return
    stored = found[0]
    if not UPDATE:
        print(f"  {what}: already present -- UPDATE=1 to correct it")
        return
    moved = changes(stored, row)
    if not moved:
        print(f"  {what}: already present, nothing to correct")
        return
    if stored.get("keys"):
        sys.exit(f"setup: {what} carries signing keys, which --update will not\n"
                 "  rewrite -- the key row would get a new osid and every\n"
                 "  signature made with the old id would stop verifying.")
    body = without_os_fields(stored)
    body.update(row)
    created(put(entity, stored["osid"], body), what, verb="updated")
    for name, old, new in moved:
        print(f"    {name}: {summarise(old)} -> {summarise(new)}")


def ensure_binding(participant_id, capability, path, mapping_url,
                   method="GET", timeout_ms=15000, retries=2):
    """A capability binding answering select only. The shape of actions,
    mappings and method is docs/adr/0005-filling-the-registry.md."""
    binding = f"{participant_id}|{capability}"
    ensure_row("ProviderSchema", {"bindingKey": {"eq": binding}}, {
        "bindingKey": binding, "participantId": participant_id,
        "capabilityCode": capability, "status": "active",
        "actions": [{"action": "select", "method": method, "path": path,
                     "mappings": mapping_url,
                     "timeoutMs": timeout_ms, "retryMax": retries,
                     "status": "active"}]}, binding)


def ensure_actions_binding(participant_id, capability, actions, base_url=None):
    """A binding that answers more than select. base_url overrides the
    participant's, for a capability served on another host.

    An action is (action, path, mappings, timeoutMs, retryMax) and may carry a
    sixth element naming its HTTP method. POST is the default because every
    upstream behind this call but AIF's two read endpoints takes one.

    A seventh element, true, says the operation declares a requestBody that
    its method alone would deny it. AIF's two GETs read their parameter from
    the body and refuse the call without one; the written-down reason is the
    requestBody block in their openapi.yaml. Omitted everywhere else, so a row
    that does not say it keeps today's behaviour."""
    binding = f"{participant_id}|{capability}"
    row = {"bindingKey": binding, "participantId": participant_id,
           "capabilityCode": capability, "status": "active",
           "actions": [{"action": action, "method": rest[0] if rest else "POST",
                        "path": path,
                        "mappings": mappings, "timeoutMs": timeout,
                        "retryMax": retries, "status": "active",
                        **({"sendsBody": True} if len(rest) > 1 and rest[1] else {})}
                       for action, path, mappings, timeout, retries, *rest in actions]}
    if base_url:
        row["baseUrl"] = base_url
    ensure_row("ProviderSchema", {"bindingKey": {"eq": binding}}, row, binding)


def schema_url(capability, version):
    """The pack URL for a capability code, derived so the two cannot drift.
    The host is the one catalogs carry in their @context."""
    return ("https://openagrinet.github.io/network-specs/"
            f"schema/{capability.partition(':')[2]}/{version}"
            "/attributes.yaml")


def ensure_capability_schema(capability, name, version):
    """What a capability code MEANS. One row per code, shared by every provider
    of it -- see docs/adr/0005-filling-the-registry.md.

    ONE row, not one per version: SchemaRegistry.json makes capabilityCode a
    unique index, so a deployment advertises a single pack per capability and
    oanfed's schema_packs() publishes exactly that set. Two providers of one
    code on different pack versions is therefore a thing the registry cannot
    hold, and the second one to register is told so rather than quietly
    leaving the first's version in place. Every SchemeApplication provider --
    AIF, KCC, PMFBY and PM-KISAN -- is on v0.2, so the row is uncontested; it
    was AIF at v0.2 beside PM-KISAN at v0.1 that this guard was written for."""
    held = search("SchemaRegistry", {"capabilityCode": {"eq": capability}})
    if held and held[0].get("version") not in (None, version):
        # Left as it stands on purpose: overwriting would move a capability
        # the other providers already answer on to a pack they do not speak.
        print(f"  {capability}: registered at {held[0]['version']}, "
              f"and this provider speaks {version}.\n"
              f"    The registry holds one pack version per capability, so the\n"
              f"    deployment still advertises {held[0]['version']}. Move every\n"
              f"    provider of {capability} to one version before relying on it.")
        return
    ensure_row("SchemaRegistry", {"capabilityCode": {"eq": capability}}, {
        "capabilityCode": capability, "name": name, "version": version,
        "schemaUrl": schema_url(capability, version),
        "status": "active"}, capability)


def ensure_participant(participant_id, payload):
    """Delete here is soft and keeps the unique index, so a wrong row is
    corrected in place -- a delete-and-recreate fails on a duplicate key."""
    ensure_row("Participant", {"participantId": {"eq": participant_id}},
               payload, participant_id)


def register_network(identity):
    """Our own entry: one node, shared by all three adapters. The registry is
    loopback-only, so this is the only place it can be written from."""
    wait_for_registry()
    print("registry: our network identity")
    ensure_participant(identity["participantId"],
                       node(identity["participantId"],
                            env("BECKN_NETWORK_NAME", identity["participantId"]),
                            list(ROLES), env("NETWORK_BASE_URL"),
                            identity["signingPublic"]))
    identity = key_osid(identity)
    KEYS.write_text(json.dumps(identity, indent=2))
    print(f"  signing key id {identity['keyId']}")


def register_provider(name):
    """One upstream, its binding and its schema. Three rows together: a provider
    with no binding answers nothing, and a binding with no schema resolves to
    no pack. A re-run with the same id changes nothing."""
    provider = PROVIDERS[name]
    require(provider_requirements(name))
    wait_for_registry()

    participant = env(f"{provider['prefix']}_PARTICIPANT_ID")

    print(f"registry: {name}")
    ensure_participant(participant,
                       upstream(participant, provider["name"],
                                env(f"{provider['prefix']}_BASE_URL")))
    if provider.get("capabilities"):
        register_capabilities(provider, participant)
        return

    capability = env(f"{provider['prefix']}_CAPABILITY")
    ensure_binding(participant, capability,
                   env(f"{provider['prefix']}_PATH", provider["default_path"]),
                   env(f"{provider['prefix']}_MAPPING_URL"),
                   method=provider["method"],
                   timeout_ms=provider.get("timeout_ms", 15000),
                   retries=provider.get("retries", 2))
    ensure_capability_schema(capability, provider["capability_name"], provider["version"])
    print(f"  binding key {participant}|{capability}")


def register_capabilities(provider, participant):
    """A provider answering more than one capability. Mappings come from this
    repo's published copies, so the folder name is all the entry carries."""
    mappings = env(f"{provider['prefix']}_MAPPING_BASE_URL").rstrip("/")
    for capability, name, version, host_var, actions in provider["capabilities"]:
        ensure_actions_binding(
            participant, capability,
            [(action, path, f"{mappings}/{mapping}", timeout, retries, *method)
             for action, path, mapping, timeout, retries, *method in actions],
            base_url=env(host_var) if host_var else None)
        ensure_capability_schema(capability, name, version)
        print(f"  binding key {participant}|{capability}")


def key_osid(identity):
    """Check the registry still holds the public half we have the private half
    for, and read back the KEY's osid: the key id the adapters sign with.

    The key's own osid, not the entry's. A verifier filters by participantId and
    then walks that record's keys matching on their osid, so a signature naming
    anything else resolves to no key and fails as an unregistered subscriber.

    The mismatch check matters because register-network creates only: a
    participant seeded against an earlier keys.json keeps that public key until
    someone rotates it deliberately. Signing with a new private half would
    produce signatures nobody can verify -- and the failure surfaces much later,
    as an authentication error with no obvious cause."""
    records = search("Participant", {"participantId": {"eq": identity["participantId"]}})
    keys = (records[0].get("keys") or []) if records else []
    if not keys:
        sys.exit(f"setup: {identity['participantId']} has no published key")

    # Bare base64 now, but an older row may still carry the label, and a
    # confusing mismatch error is worse than one tolerant line.
    published = keys[0]["key"].removeprefix("base64:")
    if published != identity["signingPublic"]:
        sys.exit(
            f"setup: {identity['participantId']} is registered with a different key.\n"
            f"  This command creates only, so re-running will not republish the key.\n"
            f"  Either restore the matching keys/keys.json, rotate the registered key\n"
            f"  with a PUT that echoes its nested osid, or pick a new BECKN_NETWORK_ID\n"
            f"  in .env -- a deleted id cannot be reused.")
    identity["keyId"] = keys[0]["osid"]
    return identity


def registered_providers():
    """The providers the registry holds a binding for, carrying the key as the
    REGISTRY spells it -- so the adapter and the caller use the same string."""
    by_participant = {env(f"{provider['prefix']}_PARTICIPANT_ID", ""): name
                      for name, provider in PROVIDERS.items()}
    found = []
    for row in search("ProviderSchema", {"status": {"eq": "active"}}):
        name = by_participant.get(row["participantId"])
        if not name:
            print(f"  skipping {row['bindingKey']}: no provider in .env has "
                  f"participant id {row['participantId']}")
            continue
        found.append((name, row["bindingKey"], row["participantId"]))
    return sorted(found)


PROVIDER_CONFIG = "__PROVIDER_CONFIG__"


def fragment(name):
    """(step id, step header, per-provider body) from a provider template.

    A template with no __PROVIDER_CONFIG__ marker is all header: nothing else
    shares its step, and its step id is the one its `- id:` line names. A
    template that is all body names the step it JOINS on the marker line, since
    it has no `- id:` of its own."""
    text = (ADAPTERS / "providers" / f"{name}.yaml.tmpl").read_text()
    head, marked, rest = text.partition(PROVIDER_CONFIG)
    joins, body = rest.partition("\n")[0].strip(), rest.partition("\n")[2]
    if not marked:
        head, body = text, ""
    if head.strip():
        declared = [line.split(":", 1)[1].strip() for line in head.splitlines()
                    if line.strip().startswith("- id:")]
        if len(declared) != 1:
            sys.exit(f"setup: {name}.yaml.tmpl must name exactly one `- id:` step")
        return declared[0], head, body
    if not joins:
        sys.exit(f"setup: {name}.yaml.tmpl is all body and names no step to join")
    return joins, "", body


def step_head(step):
    """A shared step's header, from config/adapters/steps/<Step>.yaml.tmpl.

    A step several providers join has its header here and not in any one of
    their fragments, so each of them can be served without the others. A step
    with one provider keeps its header inline and has no file here."""
    shared = ADAPTERS / "steps" / f"{step}.yaml.tmpl"
    return shared.read_text() if shared.exists() else ""


def provider_cache(providers):
    """The handler's cache plugin block, rendered only where a session lives.

    Conditional because the plugin DIALS Redis as it loads: rendering it
    always would make Redis a hard dependency of every deployment, including
    the ones that have never held a session. Rendered when it is needed
    because the provider step refuses a session binding with nowhere to keep
    it -- at startup, not on the first farmer's request.

    Which providers need it is read off their fragments rather than listed
    here, so adding a session to one is a single edit."""
    holders = sorted({name for name, _, _ in providers
                      if "session" in fragment(name)[2]})
    if not holders:
        return ""
    return ("        # Where a session lives between the call that buys it and\n"
            f"        # the calls that spend it. Here because {', '.join(holders)} holds one.\n"
            "        cache:\n"
            "          id: cache\n"
            "          config:\n"
            f"            addr: {env('REDIS_ADDR', 'redis:6379')}\n"
            f"            use_tls: \"{env('REDIS_USE_TLS', 'false')}\"")


def provider_steps(providers):
    """The providerSteps entries and their names, one entry per STEP."""
    blocks, ids = [], []
    for step, members in grouped(providers):
        bindings, head, bodies = [], step_head(step), []
        for name, participant, member_bindings in members:
            _, member_head, body = fragment(name)
            bindings += member_bindings
            if member_head:
                if head:
                    sys.exit(f"setup: the {step} step header is declared twice "
                             f"-- in {name}.yaml.tmpl and elsewhere; only one "
                             f"place may")
                head = member_head.replace("__PARTICIPANT_ID__", participant)
            bodies.append(body.replace("__PARTICIPANT_ID__", participant))
        if not head:
            sys.exit(f"setup: no provider template carries the {step} step header")
        blocks.append((head + "".join(bodies))
                      .replace("__BINDING_KEY__", ",".join(bindings)))
        ids.append(f"        - {step}")
    return "".join(blocks).rstrip("\n"), "\n".join(ids)


def grouped(providers):
    """(step id, [(name, participant, [binding, ...]), ...]) per STEP.

    By step and not by provider, because two providers can answer one
    capability -- PM-KISAN and PMFBY both answer Grievance -- and the adapter
    picks per-provider config by binding key from inside a step. Two steps with
    the same id would leave one of them unreachable.

    A provider's own several capabilities land in one step for a different
    reason: its bindings refer to each other, as PM-KISAN's OTP does."""
    by_step = {}
    for name, binding, participant in providers:
        members = by_step.setdefault(fragment(name)[0], {})
        members.setdefault(name, (participant, []))[1].append(binding)
    return [(step, [(name, participant, bindings)
                    for name, (participant, bindings) in members.items()])
            for step, members in by_step.items()]



# ------------------------------------------------------------------ configs

# Each role is a __ROLE_* placeholder prefix, a config filename, and a layer in
# the network entry's role list.
ROLES = ("consumer", "network", "provider")


def publish_url(folder):
    """Where a crawled catalog is handed in, which differs by mode.

    Single mode serves /publish from the same process; multi mode has it on the
    provider adapter, a container of its own."""
    if folder == "single-adapter":
        return "http://localhost:9201/publish"
    return "http://provider-adapter:9200/publish"


def token_url(provider, variable, serving):
    """A provider's login endpoint, read only when that provider is served.

    Its placeholder is in that provider's fragment, so a registry without it
    renders nothing that needs the value -- and asking for it anyway refuses a
    deployment over a credential it will never use."""
    return env(variable, "") if provider in serving else ""


def provider_setting(provider, variable, serving, default=""):
    """A provider's own deployment constant, under the same rule as token_url:
    read only when that provider is served, so an unused one is never asked
    for. For values that are settings rather than endpoints."""
    return env(variable, default) if provider in serving else ""


def extra_schema_domains():
    """A leading comma and the hosts, or nothing at all."""
    extra = ",".join(h.strip() for h in env("EXTRA_SCHEMA_DOMAINS", "").split(",")
                     if h.strip())
    return f",{extra}" if extra else ""


def configure_adapter(identity):
    wait_for_registry()
    providers = registered_providers()
    if not providers:
        sys.exit("setup: the registry holds no provider binding, so the adapter "
                 "would answer nothing.\n"
                 "  Register at least one first:\n"
                 "    make register-provider PROVIDER=mausamgram")
    serving = {name for name, _, _ in providers}
    print("configs: serving " + ", ".join(sorted(serving)))
    steps, step_ids = provider_steps(providers)
    cache_block = provider_cache(providers)

    # The three tier configs (multi-adapter/), then single-adapter/network-adapter,
    # which carries all three tiers' placeholders.
    for name in (*ROLES, "network-adapter"):
        folder = "single-adapter" if name == "network-adapter" else "multi-adapter"
        fname = name if name == "network-adapter" else f"{name}-adapter"
        template = (ADAPTERS / folder / f"{fname}.yaml.tmpl").read_text()
        # The provider blocks go in first: they carry placeholders of their own
        # that the shared pass below resolves.
        template = (template.replace("__PROVIDER_STEPS__", steps)
                            .replace("__PROVIDER_STEP_IDS__", step_ids)
                            .replace("__PROVIDER_CACHE__", cache_block))
        # All three adapters share the network's id and key.
        for role in (ROLES if name == "network-adapter" else (name,)):
            prefix = role.upper()
            for placeholder, value in (
                    (f"__{prefix}_SUBSCRIBER_ID__", identity["participantId"]),
                    (f"__{prefix}_KEY_ID__", identity["keyId"]),
                    (f"__{prefix}_SIGNING_PRIVATE__", identity["signingPrivate"]),
                    (f"__{prefix}_SIGNING_PUBLIC__", identity["signingPublic"]),
                    (f"__{prefix}_ENCR_PRIVATE__", identity["encrPrivate"]),
                    (f"__{prefix}_ENCR_PUBLIC__", identity["encrPublic"])):
                template = template.replace(placeholder, value)
        for placeholder, value in (
                # The token endpoints the provider fragments name. A deployment
                # fact, not a credential, so it is rendered directly -- the
                # access name and password stay as variable NAMES in the config
                # and reach the adapter through its environment.
                ("__AGMARKNET_TOKEN_URL__", token_url("agmarknet", "AGMARKNET_TOKEN_URL", serving)),
                ("__VISTAAR_TOKEN_URL__", token_url("vistaar", "VISTAAR_TOKEN_URL", serving)),
                ("__PMFBY_TOKEN_URL__", token_url("pmfby", "PMFBY_TOKEN_URL", serving)),
                ("__PMFBY_NIC_TOKEN_URL__", token_url("pmfby", "PMFBY_NIC_TOKEN_URL", serving)),
                ("__SHC_TOKEN_URL__", token_url("shc", "SHC_TOKEN_URL", serving)),
                ("__KCC_TOKEN_URL__", token_url("kcc", "KCC_TOKEN_URL", serving)),
                ("__GFR_TOKEN_URL__", token_url("gfr", "GFR_TOKEN_URL", serving)),
                # Which KIND of caller KCC's login is told this is. A constant
                # its issuer asks for beside the credential, not a secret.
                ("__KCC_ENTITY_TYPE__",
                 provider_setting("kcc", "KCC_ENTITY_TYPE", serving, "KRISHIKA")),
                # The crawler hands a crawled catalog to /publish, which signs it
                # and forwards it on. /network/publish expects a signature the
                # crawl does not carry, and in multi mode /publish is elsewhere.
                ("__DISCOVERY_PUSH_URL__", publish_url(folder)),
                # The same .env line discovery-service gets as
                # VALIDATION_SPEC_URL. Rendered from one value rather than
                # written into both, because the two validators disagreeing is
                # invisible until a request that passed signing and routing
                # dies at $.context -- which reads as an adapter bug and is
                # not. That is what the array networkId 400 was.
                ("__BECKN_SPEC_URL__", env("BECKN_SPEC_URL")),
                # Hosts added to the extended-schema allowlist on top of the
                # fixed four. Empty in every real deployment; it exists so a
                # pack that is not published yet can be served from a host on
                # the compose network and still survive a regenerate.
                ("__EXTRA_SCHEMA_DOMAINS__", extra_schema_domains()),
                # on/off in .env, true/false in the config.
                ("__FEDERATION_ENABLED__",
                 "false" if env("FEDERATION_CRAWL_PEERS", "off").lower() == "off"
                 else "true"),
                ("__FEDERATION_REFRESH_SECONDS__", env("FEDERATION_REFRESH_SECONDS", "900")),
                ("__FEDERATION_PAGE_SIZE__", env("FEDERATION_PAGE_SIZE", "100")),
                ("__FEDERATION_INTENT__", env("FEDERATION_INTENT", "")),
                # Telemetry. One switch drives all three signals: with every
                # one false the plugin builds no exporter and never dials, so
                # a stack running without the observability profile stays
                # quiet instead of logging a refused connection on a loop.
                ("__OTEL_ENABLED__", env("ADAPTER_OTEL_ENABLED", "true")),
                ("__OTLP_ENDPOINT__", env("OTLP_ENDPOINT", "otel-collector:4317")),
                ("__OTEL_ENVIRONMENT__", env("OTEL_ENVIRONMENT", "dev"))):
            template = template.replace(placeholder, value)
        if "__" in template:
            sys.exit(f"setup: {fname}.yaml still has unrendered placeholders")
        out = ADAPTERS / folder / f"{fname}.yaml"
        # A bare `docker compose up -d` before this runs starts the adapters
        # too, and Docker creates a DIRECTORY at a bind-mount source that does
        # not exist. Writing would then fail with a bare IsADirectoryError that
        # says nothing about the cause.
        if out.is_dir():
            sys.exit(
                f"setup: {out} is a directory, not a file.\n"
                f"  Docker created it, which means the adapters were started before this\n"
                f"  ran. Bring them down, remove the empty directories and retry:\n"
                f"    docker compose down\n"
                f"    rmdir config/adapters/*/*.yaml\n"
                f"    make configure-adapter")
        out.write_text(template)
        out.chmod(0o600)  # holds a private key
        print(f"  config/adapters/{folder}/{fname}.yaml")


# ---------------------------------------------------------------- commands

def need_identity():
    """keys.json with the key id register-network read back into it."""
    if not KEYS.exists():
        sys.exit("setup: keys/keys.json does not exist -- run `make keys` first")
    identity = json.loads(KEYS.read_text())
    if not identity.get("keyId"):
        sys.exit("setup: keys/keys.json carries no key id, so nothing could sign.\n"
                 "  Run `make register-network` -- it reads the id back from the\n"
                 "  registry row it writes.")
    return identity


def check_mappings():
    """Fetch every registered mapping URL and report the ones that are gone.

    A binding names its mapping by URL, and most of ours point at a BRANCH.
    That makes a branch rename or delete a silent outage: the registry row is
    still valid, the adapter still routes, and the call fails at mapping-fetch
    time with NET_INTERNAL_ERROR -- which says nothing about a URL. Renaming
    `mandi-migration-pilot` to `bv-migration` broke the mausamgram select
    exactly this way, and nothing noticed until a request was tried by hand.

    Read-only. It changes nothing, so it is safe to run after any branch work.
    """
    wait_for_registry()
    rows = search("ProviderSchema", {})
    if not rows:
        sys.exit("setup: the registry holds no provider binding to check")
    broken = 0
    for row in sorted(rows, key=lambda r: r.get("bindingKey") or ""):
        for action in row.get("actions") or []:
            url = action.get("mappings")
            if not url:
                continue
            label = f"{row.get('bindingKey')} {action.get('action')}"
            try:
                req = urllib.request.Request(url, method="GET")
                with urllib.request.urlopen(req, timeout=20) as r:
                    status = r.status
            except urllib.error.HTTPError as e:
                status = e.code
            except Exception as e:
                print(f"  {label}: UNREACHABLE -- {type(e).__name__}")
                print(f"    {url}")
                broken += 1
                continue
            if status == 200:
                print(f"  {label}: ok")
            else:
                print(f"  {label}: HTTP {status}")
                print(f"    {url}")
                broken += 1
    if broken:
        sys.exit(f"setup: {broken} mapping URL(s) do not resolve.\n"
                 "  A select against those bindings fails at mapping-fetch\n"
                 "  time with NET_INTERNAL_ERROR, which does not name the URL.\n"
                 "  Correct the *_MAPPING_URL in .env, then:\n"
                 "    make register-provider PROVIDER=<name> UPDATE=1")
    print("all mapping URLs resolve")


def main(argv):
    global UPDATE
    load_dotenv()
    command = argv[0] if argv else ""

    if command == "keys":
        require(["BECKN_NETWORK_ID"])
        load_or_generate_keys()
    elif command == "register-network":
        require(network_requirements())
        register_network(load_or_generate_keys())
    elif command == "register-provider":
        flags = [a for a in argv[1:] if a.startswith("-")]
        names = [a for a in argv[1:] if not a.startswith("-")]
        if len(names) != 1 or names[0] not in PROVIDERS \
                or set(flags) - {"--update"}:
            sys.exit("setup: register-provider takes one of "
                     + ", ".join(PROVIDERS) + ", optionally with --update")
        UPDATE = "--update" in flags
        register_provider(names[0])
    elif command == "configure-adapter":
        configure_adapter(need_identity())
    elif command == "check-mappings":
        check_mappings()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
