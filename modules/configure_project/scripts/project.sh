#!/usr/bin/env bash
# Manages the watsonx.ai project over the IBM watsonx platform API.
#
# Usage: project.sh <create|update|delete>
#   create  Creates the project, unless a project with the same name already exists.
#   update  Patches the project with the current name, description and compute settings.
#           The project is addressed by ID, so a changed name is applied as a rename.
#   delete  Deletes the project with the given ID. Does nothing when no ID is recorded.
#
# Expected environment:
#   region           always
#   iam_token        create, update ("Bearer <token>")
#   project_payload  create (JSON, includes the project name)
#   project_id       update, delete
#   project_patch    update (JSON)
#
# The delete action runs from a destroy time provisioner, which cannot read provider
# data sources, so no iam_token is passed. The token is then obtained from an API key in
# the environment (IBMCLOUD_API_KEY, IC_API_KEY or TF_VAR_ibmcloud_api_key).

set -o errexit
set -o nounset
set -o pipefail

# jq may have been installed into /tmp by the configure_user module.
export PATH=$PATH:/tmp

action="${1:-}"

# Map a region to the IBM watsonx platform API host.
# Sets the global variable dataplatform_api.
set_dataplatform_api() {
    local region="$1"
    case "$region" in
        us-south) dataplatform_api="https://api.dataplatform.cloud.ibm.com" ;;
        eu-gb) dataplatform_api="https://api.eu-gb.dataplatform.cloud.ibm.com" ;;
        eu-de) dataplatform_api="https://api.eu-de.dataplatform.cloud.ibm.com" ;;
        jp-tok) dataplatform_api="https://api.jp-tok.dataplatform.cloud.ibm.com" ;;
        au-syd) dataplatform_api="https://api.au-syd.dai.cloud.ibm.com" ;;
        ca-tor) dataplatform_api="https://api.ca-tor.dai.cloud.ibm.com" ;;
        *) echo "Unknown region: $region" >&2 && exit 1 ;;
    esac
}

# Resolve an IAM access token.
# Uses the token passed in by Terraform (iam_token, "Bearer <token>") when present.
# Otherwise exchanges an API key from the environment, which is what the destroy time
# provisioner relies on.
# Sets the global variable token.
set_token() {
    if [ -n "${iam_token:-}" ]; then
        token="$(echo "$iam_token" | awk '{print $2}')"
        return
    fi

    local api_key="${IBMCLOUD_API_KEY:-${IC_API_KEY:-${TF_VAR_ibmcloud_api_key:-}}}"
    if [ -z "$api_key" ]; then
        echo "No IAM token was passed in and none of IBMCLOUD_API_KEY, IC_API_KEY or TF_VAR_ibmcloud_api_key is set." >&2
        exit 1
    fi

    local iam_endpoint="${IBMCLOUD_IAM_API_ENDPOINT:-https://iam.cloud.ibm.com}"
    local grant_type="urn:ibm:params:oauth:grant-type:apikey" # pragma: allowlist secret
    local response
    response="$(curl --silent --show-error --fail --retry 3 --retry-delay 2 \
        -X POST "${iam_endpoint}/identity/token" \
        --header "Content-Type: application/x-www-form-urlencoded" \
        --header "Accept: application/json" \
        --data-urlencode "grant_type=${grant_type}" \
        --data-urlencode "apikey=${api_key}")"
    token="$(echo "$response" | jq -r '.access_token')"
    if [ -z "$token" ] || [ "$token" == "null" ]; then # pragma: allowlist secret
        echo "Failed to obtain an IAM token from the API key." >&2
        exit 1
    fi
}

# Perform an HTTP call against the platform API.
# Usage: api_call <METHOD> <URL> [JSON body]
# Prints the response body on stdout and fails on a non 2xx status code.
api_call() {
    local method="$1"
    local url="$2"
    local body="${3:-}"
    local tmp
    tmp="$(mktemp)"

    local status
    if [ -n "$body" ]; then
        status="$(curl --silent --show-error --location --retry 3 --retry-delay 2 \
            --output "$tmp" --write-out "%{http_code}" \
            -X "$method" "$url" \
            --header "Content-Type: application/json" \
            --header "Accept: application/json" \
            --header "Authorization: Bearer $token" \
            --data-raw "$body")"
    else
        status="$(curl --silent --show-error --location --retry 3 --retry-delay 2 \
            --output "$tmp" --write-out "%{http_code}" \
            -X "$method" "$url" \
            --header "Accept: application/json" \
            --header "Authorization: Bearer $token")"
    fi

    cat "$tmp"
    rm -f "$tmp"

    if [ "$status" -lt 200 ] || [ "$status" -ge 300 ]; then
        echo "" >&2
        echo "$method $url returned HTTP $status" >&2
        return 1
    fi
}

# Find a project ID by its name. Prints the ID, or nothing when not found.
# Usage: find_project_id <project name>
find_project_id() {
    local name="$1"
    local encoded
    encoded="$(jq -rn --arg v "$name" '$v | @uri')"
    api_call GET "${dataplatform_api}/v2/projects?name=${encoded}&limit=100" |
        jq -r --arg name "$name" '.resources[]? | select(.entity.name == $name) | .metadata.guid' |
        head -n 1
}

if ! command -v jq > /dev/null 2>&1; then
    echo "jq is required but was not found on PATH." >&2
    exit 1
fi

case "$action" in
    create | update | delete) ;;
    *)
        echo "Usage: $0 <create|update|delete>" >&2
        exit 1
        ;;
esac

# shellcheck disable=SC2154
if [ "$action" == "delete" ] && [ -z "${project_id:-}" ]; then
    echo "No project ID recorded, nothing to delete."
    exit 0
fi

# shellcheck disable=SC2154
set_dataplatform_api "$region"
set_token

# shellcheck disable=SC2154
case "$action" in
    create)
        # The project name is read from the payload.
        project_name="$(echo "$project_payload" | jq -r '.name')"
        existing_id="$(find_project_id "$project_name")"
        if [ -n "$existing_id" ]; then
            echo "Project '$project_name' already exists with ID $existing_id, skipping create."
            exit 0
        fi
        response="$(api_call POST "${dataplatform_api}/transactional/v2/projects?verify_unique_name=true" "$project_payload")"
        echo "Created project '$project_name': $(echo "$response" | jq -r '.location // .')"
        ;;
    update)
        api_call PATCH "${dataplatform_api}/v2/projects/${project_id}" "$project_patch" > /dev/null
        echo "Updated project ${project_id}."
        ;;
    delete)
        api_call DELETE "${dataplatform_api}/transactional/v2/projects/${project_id}" > /dev/null
        echo "Deleted project ${project_id}."
        ;;
esac
