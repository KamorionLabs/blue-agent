#!/bin/bash
set -e

# Start the Azure DevOps agent in a Linux container
#
# This script handles both regular agent execution and template container creation.
# Template containers are special agents that serve as references for KEDA auto-scaling.
#
# Template Container Logic:
# - When AZP_TEMPLATE_JOB=1, the agent runs as a template container
# - Template containers register with Azure DevOps (capabilities included) and exit without starting the agent, so they never process jobs
# - KEDA uses the template agent as a reference for scaling decisions
# - This prevents scaling errors when no agents are initially available
#
# Agent is always registered. It is removed from the server only when the agent is not a template job. After AZP_IDLE_TIMEOUT secs without a job (default 60), it tries to shut down the agent gracefully, waiting for the current job to finish, if any. Long-lived agents (Helm chart with auto-scaling disabled) set AZP_IDLE_TIMEOUT=0 to stay registered until they receive a job.
#
# Environment variables:
# - AZP_AGENT_NAME: Agent name (default: hostname)
# - AZP_AUTH: Authentication used to register the agent, "PAT", "SP" for a Microsoft Entra service principal or "WI" for Microsoft Entra Workload ID (default: PAT)
# - AZURE_AUTHORITY_HOST, AZURE_CLIENT_ID, AZURE_FEDERATED_TOKEN_FILE, AZURE_TENANT_ID: Workload identity, injected by the Azure Workload Identity webhook (AZP_AUTH=WI)
# - AZP_CONFIG_DIR: Directory the register container writes the agent configuration to, read by the run and unregister containers (AZP_ROLE other than agent)
# - AZP_CLIENT_ID: Service principal client ID (AZP_AUTH=SP)
# - AZP_CLIENT_SECRET: Service principal client secret (AZP_AUTH=SP)
# - AZP_CLIENT_SECRET_FILE: File containing the service principal client secret, used when AZP_CLIENT_SECRET is not set (default: empty)
# - AZP_CUSTOM_CERT_PEM: Custom SSL certificates directory (default: empty)
# - AZP_IDLE_TIMEOUT: Seconds to wait for a job before removing an idle agent (default: 60) - 0 disables the idle timeout
# - AZP_POOL: Agent pool name
# - AZP_ROLE: "agent" registers, runs and removes the agent in this container (default). To keep the workload identity out of the container that runs the jobs, three containers of one pod share the work:
#   "register" (init container, AZP_AUTH=WI) registers the agent and writes its configuration to AZP_CONFIG_DIR,
#   "run" (no credential) runs the agent with that configuration and, on SIGTERM, asks for its removal through AZP_SIGNAL_DIR,
#   "unregister" (native sidecar, AZP_AUTH=WI) removes the agent after AZP_IDLE_TIMEOUT, on request, or when the pod stops
# - AZP_SIGNAL_DIR: Directory the run container writes the removal request to, read by the unregister container
# - AZP_TEMPLATE_JOB: Template job flag (default: 0) - when set to 1, creates template container
# - AZP_TENANT_ID: Service principal tenant ID (AZP_AUTH=SP)
# - AZP_TOKEN: Personal access token (AZP_AUTH=PAT)
# - AZP_TOKEN_FILE: File containing the personal access token, used when AZP_TOKEN is not set (default: empty)
# - AZP_URL: Server URL
# - AZP_URL_FILE: File containing the server URL, used when AZP_URL is not set (default: empty)
# - AZP_WORK: Work directory

##
# Misc functions
##

write_header() {
  lightcyan='\033[1;36m'
  nocolor='\033[0m'
  echo -e "${lightcyan}➡️ $1${nocolor}"
}

write_warning() {
  yellow='\033[1;33m'
  nocolor='\033[0m'
  echo -e "${yellow}⚠️ $1${nocolor}"
}

raise_error() {
  red='\033[1;31m'
  nocolor='\033[0m'
  echo 1>&2 -e "${red}❌ $1${nocolor}"
}

##
# Argument parsing
##

# Read a variable from the file named by "<name>_FILE" when the variable itself is empty
# Used with files mounted by the Secrets Store CSI Driver, which do not depend on a synchronized Kubernetes Secret
read_from_file() {
  local name=$1
  local file_name="${1}_FILE"
  if [ -z "${!name}" ] && [ -n "${!file_name}" ]; then
    if [ ! -r "${!file_name}" ]; then
      raise_error "File ${!file_name} from ${file_name} environment variable is not readable"
      exit 1
    fi
    printf -v "$name" '%s' "$(tr -d '\r\n' < "${!file_name}")"
  fi
}

read_from_file AZP_URL
read_from_file AZP_TOKEN
read_from_file AZP_CLIENT_SECRET

if [ -z "$AZP_URL" ]; then
  raise_error "Missing AZP_URL environment variable"
  exit 1
fi

AZP_ROLE="${AZP_ROLE:-agent}"
case "$AZP_ROLE" in
  agent) ;;
  register | run | unregister)
    if [ -z "$AZP_CONFIG_DIR" ]; then
      raise_error "Missing AZP_CONFIG_DIR environment variable, required with AZP_ROLE=${AZP_ROLE}"
      exit 1
    fi
    if [ "$AZP_ROLE" != "run" ] && [ "${AZP_AUTH^^}" != "WI" ]; then
      raise_error "AZP_ROLE=${AZP_ROLE} requires AZP_AUTH=WI"
      exit 1
    fi
    ;;
  *)
    raise_error "Unsupported AZP_ROLE value (${AZP_ROLE}), use agent, register, run or unregister"
    exit 1
    ;;
esac

client_secret=""
if [ "$AZP_ROLE" == "run" ]; then
  # The agent container of an isolated pod holds no credential: the "register" container registered the agent and the "unregister" container removes it
  auth_args=()
else
  AZP_AUTH="${AZP_AUTH:-PAT}"
  case "${AZP_AUTH^^}" in
    PAT)
      if [ -z "$AZP_TOKEN" ]; then
        raise_error "Missing AZP_TOKEN environment variable"
        exit 1
      fi
      auth_args=(--auth PAT --token "$AZP_TOKEN")
      # The agent and the jobs it runs inherit this environment, the token is only needed to configure and remove the agent
      unset AZP_TOKEN
      ;;
    SP)
      for name in AZP_CLIENT_ID AZP_CLIENT_SECRET AZP_TENANT_ID; do
        if [ -z "${!name}" ]; then
          raise_error "Missing $name environment variable, required with AZP_AUTH=SP"
          exit 1
        fi
      done
      # The client secret is passed through the environment, not the command line, and only to the configuration commands
      auth_args=(--auth SP --clientid "$AZP_CLIENT_ID" --tenantid "$AZP_TENANT_ID")
      client_secret="$AZP_CLIENT_SECRET"
      unset AZP_CLIENT_SECRET
      ;;
    WI)
      for name in AZURE_AUTHORITY_HOST AZURE_CLIENT_ID AZURE_FEDERATED_TOKEN_FILE AZURE_TENANT_ID; do
        if [ -z "${!name}" ]; then
          raise_error "Missing $name environment variable, required with AZP_AUTH=WI (is the pod labeled for the Azure Workload Identity webhook?)"
          exit 1
        fi
      done
      # Azure DevOps accepts a Microsoft Entra access token in place of a personal access token
      auth_args=(--auth PAT)
      # Kept as shell variables to configure and remove the agent, but not inherited by the agent and its jobs, where they would override the identity of the pipeline service connections
      export -n AZURE_AUTHORITY_HOST AZURE_CLIENT_ID AZURE_FEDERATED_TOKEN_FILE AZURE_TENANT_ID
      ;;
    *)
      raise_error "Unsupported AZP_AUTH value (${AZP_AUTH}), use PAT, SP or WI"
      exit 1
      ;;
  esac
fi

# Exchange the federated token of the workload identity for a Microsoft Entra access token to Azure DevOps
# The projected token is refreshed by the kubelet, so a new access token is requested for each configuration command
workload_identity_token() {
  curl --silent --show-error --fail --retry 3 \
    --request POST "${AZURE_AUTHORITY_HOST%/}/${AZURE_TENANT_ID}/oauth2/v2.0/token" \
    --data-urlencode "client_id=${AZURE_CLIENT_ID}" \
    --data-urlencode "scope=499b84ac-1321-427f-aa17-267ca6975798/.default" \
    --data-urlencode "grant_type=client_credentials" \
    --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
    --data-urlencode "client_assertion@${AZURE_FEDERATED_TOKEN_FILE}" \
    | jq --raw-output --exit-status '.access_token'
}

# Run the agent configuration script with the authentication arguments
config_agent() {
  if [ "${AZP_AUTH^^}" = "WI" ]; then
    local token
    if ! token=$(workload_identity_token); then
      raise_error "Failed to get a Microsoft Entra access token with the workload identity ${AZURE_CLIENT_ID}"
      return 1
    fi
    VSTS_AGENT_INPUT_TOKEN="$token" bash config.sh "$@" "${auth_args[@]}"
  elif [ -n "$client_secret" ]; then
    VSTS_AGENT_INPUT_CLIENTSECRET="$client_secret" bash config.sh "$@" "${auth_args[@]}"
  else
    bash config.sh "$@" "${auth_args[@]}"
  fi
}

if [ -z "$AZP_POOL" ]; then
  raise_error "Missing AZP_POOL environment variable"
  exit 1
fi

# If name is not set, use the hostname
if [ -z "$AZP_AGENT_NAME" ]; then
  write_warning "Missing AZP_AGENT_NAME environment variable, using hostname"
  AZP_AGENT_NAME=$(hostname)
fi

# The register and unregister containers of an isolated pod never run a job
if [ ! -w "$AZP_WORK" ] && [ "$AZP_ROLE" != "register" ] && [ "$AZP_ROLE" != "unregister" ]; then
  write_warning "Work dir AZP_WORK (${AZP_WORK}) does not exist, creating it, but reliability is not guaranteed"
  mkdir -p "$AZP_WORK"
fi

if [ "$AZP_TEMPLATE_JOB" == "1" ]; then
  write_warning "Template job enabled, agent cannot be used for running jobs - see documentation for details"
  is_template_job="true"
  AZP_AGENT_NAME="${AZP_AGENT_NAME}-template"
fi

write_header "Running agent $AZP_AGENT_NAME in pool $AZP_POOL"

##
# Cleanup function
##

unregister() {
  write_header "Removing agent"

  # If the agent has some running jobs, the configuration removal process will fail ; so, give it some time to finish the job
  while true; do
    # If the agent is removed successfully, exit the loop
    config_agent remove \
        --unattended \
      && break

    echo "A job is still running, waiting 15 seconds before retrying the removal"
    sleep 15
  done
}

##
# Custom SSL certificates
##

write_header "Adding custom SSL certificates"

copy_and_show() {
  local src_dir=$1
  local dest_dir=$2
  mkdir -p "$dest_dir"
  cp "$src_dir"/*.crt "$dest_dir"/
  for cert_file in "$src_dir"/*.crt; do
    echo "Adding certificate $(basename "$cert_file")"
    openssl x509 -inform PEM -in "$cert_file" -noout -issuer -subject -dates
  done
}

if [ -d "$AZP_CUSTOM_CERT_PEM" ] && [ "$(ls -A "$AZP_CUSTOM_CERT_PEM")" ]; then
  echo "Searching for *.crt in $AZP_CUSTOM_CERT_PEM"

  # Debian-family or Alpine
  if [ -f /etc/debian_version ] || [ -f /etc/alpine-release ]; then
    copy_and_show "$AZP_CUSTOM_CERT_PEM" /usr/local/share/ca-certificates
    echo "Updating certificates keychain"
    update-ca-certificates

  # RHEL-family
  elif [ -f /etc/redhat-release ]; then
    copy_and_show "$AZP_CUSTOM_CERT_PEM" /etc/ca-certificates/trust-source/anchors
    echo "Updating certificates keychain"
    update-ca-trust extract

  # Unknown distro
  else
    echo "Unrecognised distribution – manual certificate installation required" >&2
    exit 1
  fi
else
  echo "No custom SSL certificate provided"
fi

##
# Agent removal by the unregister container of an isolated pod
##

# Removes the agent through the REST API, as "config.sh remove" does: the server refuses to delete an agent running a job
remove_agent() {
  local token status
  if ! token=$(workload_identity_token); then
    raise_error "Failed to get a Microsoft Entra access token with the workload identity ${AZURE_CLIENT_ID}"
    return 1
  fi
  # The token goes through a pipe, neither the command line nor a temporary file
  if ! status=$(printf 'Authorization: Bearer %s\n' "$token" | curl --silent --show-error --retry 3 --output /dev/null --write-out '%{http_code}' \
    --request DELETE "${AZP_URL%/}/_apis/distributedtask/pools/${pool_id}/agents/${agent_id}?api-version=7.1" \
    --header @-); then
    return 1
  fi
  case "$status" in
    2??) echo "Agent ${agent_id} removed from pool ${pool_id}" ;;
    404) echo "Agent ${agent_id} is no longer in pool ${pool_id}" ;;
    *)
      echo "Azure DevOps answered HTTP ${status} to the removal of agent ${agent_id}"
      return 1
      ;;
  esac
}

# Retries until the job running on the agent, if any, is done
remove_agent_when_idle() {
  write_header "Removing agent"
  until remove_agent; do
    echo "A job is still running, waiting 15 seconds before retrying the removal"
    sleep 15
  done
}

if [ "$AZP_ROLE" == "unregister" ]; then
  # Read once, from the volume only the register container writes to
  agent_settings=$(< "${AZP_CONFIG_DIR}/.agent")
  # The agent writes its settings with a UTF-8 byte order mark
  agent_settings="${agent_settings#$'\xEF\xBB\xBF'}"
  agent_id=$(jq --raw-output --exit-status '.agentId' <<< "$agent_settings")
  pool_id=$(jq --raw-output --exit-status '.poolId' <<< "$agent_settings")
  write_header "Watching agent ${agent_id} in pool ${pool_id}"

  # Native sidecar: the kubelet stops it once the agent container has exited
  trap 'remove_agent_when_idle; exit 0' TERM INT

  # Same idle timeout as the agent container would apply, and removal on request of the agent container when it is stopped
  idle_timeout="${AZP_IDLE_TIMEOUT:-60}"
  if ! [[ "$idle_timeout" =~ ^[0-9]+$ ]]; then
    write_warning "Invalid AZP_IDLE_TIMEOUT value (${idle_timeout}), using the default of 60 seconds"
    idle_timeout=60
  fi
  while [ ! -e "${AZP_SIGNAL_DIR}/remove" ] && { [ "$idle_timeout" -eq 0 ] || [ "$SECONDS" -lt "$idle_timeout" ]; }; do
    sleep 5 &
    wait $! || true
  done
  remove_agent_when_idle

  # A native sidecar that exits is restarted, so it waits to be stopped
  trap 'exit 0' TERM INT
  while true; do
    sleep 3600 &
    wait $! || true
  done
fi

##
# Agent configuration
##

cd $(dirname "$0")

# Files written by "config.sh" that the agent reads to run
agent_config_files=(.agent .credentials .credentials_rsaparams .env .path)

if [ "$AZP_ROLE" == "run" ]; then
  write_header "Using the agent registered by the register container"
  for file in "${agent_config_files[@]}"; do
    if [ -e "${AZP_CONFIG_DIR}/${file}" ]; then
      cp "${AZP_CONFIG_DIR}/${file}" "$file"
    elif [[ "$file" =~ ^\.(agent|credentials|credentials_rsaparams)$ ]]; then
      raise_error "Missing ${file} in ${AZP_CONFIG_DIR}, written by the register container"
      exit 1
    fi
  done
else
  write_header "Configuring agent"

  config_agent \
    --acceptTeeEula \
    --agent "$AZP_AGENT_NAME" \
    --pool "$AZP_POOL" \
    --replace \
    --unattended \
    --url "$AZP_URL" \
    --work "$AZP_WORK" &

  # Fake the exit code of the agent for the prevent Kubernetes to detect the pod as failed (this is intended)
  # See: https://stackoverflow.com/a/62183992/12732154
  wait $!

  # The configuration already reports the system capabilities KEDA matches against (parent), so the template agent is
  # never started: an online agent, even for a minute, can be assigned a real job and kill it when it stops
  if [ "$is_template_job" == "true" ]; then
    write_header "Template agent registered with its capabilities, it stays offline"
    exit 0
  fi

  if [ "$AZP_ROLE" == "register" ]; then
    write_header "Handing the agent over to the agent container"
    for file in "${agent_config_files[@]}"; do
      if [ -e "$file" ]; then
        cp "$file" "${AZP_CONFIG_DIR}/${file}"
      fi
    done
    exit 0
  fi
fi

##
# Agent execution
##

write_header "Running agent"

if [ "$AZP_ROLE" == "run" ]; then
  # The unregister container removes the agent: after the idle timeout, when the pod stops, or when asked to on SIGTERM
  # Removal waits for the current job, then the agent stops listening and this container exits
  trap 'exit 0' EXIT
  trap 'touch "${AZP_SIGNAL_DIR}/remove"; wait "$agent_pid" || true; exit 130' INT
  trap 'touch "${AZP_SIGNAL_DIR}/remove"; wait "$agent_pid" || true; exit 143' TERM
else
  # Running it with the --once flag at the end will shut down the agent after the build is executed
  # Unregister on success
  trap 'unregister; exit 0' EXIT
  # Unregister on Ctrl+C
  trap 'unregister; exit 130' INT
  # Unregister on SIGTERM
  trap 'unregister; exit 143' TERM
  # Run the countdown for fast-clean if no job is using the agent after a delay
  # Disabled (0) for long-lived agents, e.g. when deployed without auto-scaling, otherwise the agent would be removed after the delay and the container would restart in a loop (see #361)
  idle_timeout="${AZP_IDLE_TIMEOUT:-60}"
  if ! [[ "$idle_timeout" =~ ^[0-9]+$ ]]; then
    write_warning "Invalid AZP_IDLE_TIMEOUT value (${idle_timeout}), using the default of 60 seconds"
    idle_timeout=60
  fi
  if [ "$idle_timeout" -gt 0 ]; then
    echo "Agent will be removed if no job is received within ${idle_timeout} seconds"
    sleep "$idle_timeout" && unregister &
  else
    echo "Idle timeout disabled, agent stays registered until it receives a job"
  fi
fi
# Run the agent
bash run-docker.sh "$@" --once &
agent_pid=$!

# Fake the exit code of the agent for the prevent Kubernetes to detect the pod as failed (this is intended)
# See: https://stackoverflow.com/a/62183992/12732154
wait $agent_pid

##
# Diagnostics
##

write_header "Printing agent diag logs"

cat $AGENT_DIAGLOGPATH/*.log
