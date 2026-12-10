#!/usr/bin/env bash
# Manages the watsonx.ai COS storage delegation over the IBM watsonx platform API.
#
# Usage: storage_delegation.sh <create|update|delete>
#   create  Creates the delegation, or patches it when it already exists.
#   update  Patches the delegation with the current KMS key and scope.
#   delete  Deletes the delegation. Does nothing when it is not found.
#
# Expected environment:
#   region              always
#   iam_token           create, update ("Bearer <token>")
#   delegation_payload  create, update (JSON, includes cos_instance_id)
#   cos_instance_id     delete only. For create and update it is read from the payload.
#
# The delete action runs from a destroy time provisioner, which cannot read provider
# data sources, so no iam_token is passed. The token is then obtained from an API key in
# the environment (IBMCLOUD_API_KEY).

set -o errexit
set -o nounset
set -o pipefail

# jq may have been installed into /tmp by the configure_user module.
export PATH=$PATH:/tmp

action="${1:-}"

# Map a region to the IBM watsonx platform UI host, which serves the
# storage delegation API under /api/rest/v1.
# Sets the global variable storage_delegation_api.
set_storage_delegation_api() {
    local region="$1"
    local host
    case "$region" in
        us-south) host="dataplatform.cloud.ibm.com" ;;
        eu-gb) host="eu-gb.dataplatform.cloud.ibm.com" ;;
        eu-de) host="eu-de.dataplatform.cloud.ibm.com" ;;
        jp-tok) host="jp-tok.dataplatform.cloud.ibm.com" ;;
        au-syd) host="au-syd.dai.cloud.ibm.com" ;;
        ca-tor) host="ca-tor.dai.cloud.ibm.com" ;;
        *) echo "Unknown region: $region" >&2 && exit 1 ;;
    esac
    storage_delegation_api="https://${host}/api/rest/v1/storage-delegations"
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

    local api_key="${IBMCLOUD_API_KEY:-}" # pragma: allowlist secret
    if [ -z "$api_key" ]; then
        echo "No IAM token was passed in and IBMCLOUD_API_KEY is not set." >&2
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
# Sets the global variable http_status.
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

    http_status="$status"
    if [ "$status" -lt 200 ] || [ "$status" -ge 300 ]; then
        echo "" >&2
        echo "$method $url returned HTTP $status" >&2
        cat "$tmp" >&2
        rm -f "$tmp"
        return 1
    fi

    cat "$tmp"
    rm -f "$tmp"
}

if ! command -v jq > /dev/null 2>&1; then
    echo "jq is required but was not found on PATH." >&2
    exit 1
fi

# create and update get the COS instance ID from the payload, delete gets it directly.
if [ -n "${delegation_payload:-}" ]; then
    cos_instance_id="$(echo "$delegation_payload" | jq -r '.cos_instance_id')"
fi

# shellcheck disable=SC2154
set_storage_delegation_api "$region"
set_token

# shellcheck disable=SC2154
case "$action" in
    create)
        if api_call GET "${storage_delegation_api}/${cos_instance_id}" > /dev/null 2>&1; then
            echo "Storage delegation for COS instance $cos_instance_id already exists, updating it."
            api_call PATCH "${storage_delegation_api}/${cos_instance_id}" "$delegation_payload" > /dev/null
        else
            # The COS instance, the KMS key or the authorization policy between them may not
            # have propagated yet, which the API reports as HTTP 404. Retry on 404 only.
            max_attempts=10
            retry_delay=10
            attempt=1
            until api_call POST "$storage_delegation_api" "$delegation_payload" > /dev/null; do
                if [ "$http_status" != "404" ] || [ "$attempt" -ge "$max_attempts" ]; then
                    exit 1
                fi
                echo "Got HTTP 404, retrying in ${retry_delay}s (attempt ${attempt}/${max_attempts})." >&2
                sleep "$retry_delay"
                attempt=$((attempt + 1))
            done
            echo "Created storage delegation for COS instance $cos_instance_id."
        fi
        ;;
    update)
        api_call PATCH "${storage_delegation_api}/${cos_instance_id}" "$delegation_payload" > /dev/null
        echo "Updated storage delegation for COS instance $cos_instance_id."
        ;;
    delete)
        if ! api_call GET "${storage_delegation_api}/${cos_instance_id}" > /dev/null 2>&1; then
            echo "Storage delegation for COS instance $cos_instance_id was not found, nothing to delete."
            exit 0
        fi
        api_call DELETE "${storage_delegation_api}/${cos_instance_id}" > /dev/null
        echo "Deleted storage delegation for COS instance $cos_instance_id."
        ;;
    *)
        echo "Usage: $0 <create|update|delete>" >&2
        exit 1
        ;;
esac
