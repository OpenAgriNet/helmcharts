#!/usr/bin/env bash
# Emit a skills manifest based on the exact source commit used to build Bharat API.
set -euo pipefail

if [[ $# != 2 || ! $2 =~ ^[a-f0-9]{40}$ ]]; then
  echo 'Usage: render-bv-mausamgram-skills.sh BH_API_REPO FULL_COMMIT_SHA' >&2
  exit 2
fi

source_manifest=$(git -C "$1" show "$2:assets/prompts/manifest.yaml")
if [[ $(yq '.agents.chat.enabled_skills | tag' <<< "$source_manifest") != '!!seq' ]] ||
   [[ $(yq '(.agents.chat.enabled_skills | any_c(. == "weather.forecast")) and
             (.agents.chat.enabled_skills | any_c(. == "location.resolve"))' <<< "$source_manifest") != true ]]; then
  echo 'Review the Bharat API skills schema and weather selection for this commit.' >&2
  exit 1
fi

yq '.agents.chat.enabled_skills |= filter(. != "weather.agromet") |
    with(select(.agents.chat.preloaded_skills | tag == "!!seq");
      .agents.chat.preloaded_skills |= filter(. != "weather.agromet"))' <<< "$source_manifest"
