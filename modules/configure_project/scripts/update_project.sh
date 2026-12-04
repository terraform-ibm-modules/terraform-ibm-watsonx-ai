#!/usr/bin/env bash
# Patches the watsonx.ai project with the current name, description and compute settings.
# The project is addressed by ID, so a changed name is applied as a rename.
# Expected environment: iam_token, region, project_id, project_patch (JSON).

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# shellcheck disable=SC2154
set_dataplatform_api "$region"
set_token

# shellcheck disable=SC2154
api_call PATCH "${dataplatform_api}/v2/projects/${project_id}" "$project_patch" > /dev/null
echo "Updated project ${project_id}."
