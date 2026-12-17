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
# Agent is always registered. It is removed from the server only when the agent is not a template job. After AZP_IDLE_TIMEOUT secs without a job (default 60), it removes the agent and stops it; an agent already running a job is left alone, and removed when it stops after the job. Long-lived agents (Helm chart with auto-scaling disabled) set AZP_IDLE_TIMEOUT=0 to stay registered until they receive a job.
#
# Environment variables:
# - AZP_AGENT_NAME: Agent name (default: hostname)
# - AZP_AUTH: Authentication used to register the agent, "PAT", "SP" for a Microsoft Entra service principal or "WI" for Microsoft Entra Workload ID (default: PAT)
# - AZURE_AUTHORITY_HOST, AZURE_CLIENT_ID, AZURE_FEDERATED_TOKEN_FILE, AZURE_TENANT_ID: Workload identity, injected by the Azure Workload Identity webhook (AZP_AUTH=WI)
# - AZP_CLIENT_ID: Service principal client ID (AZP_AUTH=SP)
# - AZP_CLIENT_SECRET: Service principal client secret (AZP_AUTH=SP)
# - AZP_CLIENT_SECRET_FILE: File containing the service principal client secret, used when AZP_CLIENT_SECRET is not set (default: empty)
# - AZP_CUSTOM_CERT_PEM: Custom SSL certificates directory (default: empty)
# - AZP_IDLE_TIMEOUT: Seconds to wait for a job before removing an idle agent (default: 60) - 0 disables the idle timeout
# - AZP_POOL: Agent pool name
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

AZP_AUTH="${AZP_AUTH:-PAT}"
client_secret=""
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

if [ ! -w "$AZP_WORK" ]; then
  write_warning "Work dir AZP_WORK (${AZP_WORK}) does not exist, creating it, but reliability is not guaranteed"
  mkdir -p "$AZP_WORK"
fi

# For security reasons, empty the work and temp directories a previous run of the container may have left (restart of a long-lived agent) -- Sharing data between pipelines is a security risk
# Done at start, not in a preStop hook: the hook runs before SIGTERM, and would delete the files of the job the agent is still finishing
# Without CAP_DAC_OVERRIDE, root cannot delete the entries of a read-only directory (a Go module cache for example): make them writable first,
# and only warn if some files remain, so the agent still starts
shopt -s dotglob nullglob
for dir in "$AZP_WORK" "$TMPDIR"; do
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    chmod -R u+w -- "${dir:?}" 2> /dev/null || true
    rm -rf -- "${dir:?}"/* || write_warning "Cannot empty ${dir}, files of a previous run may remain"
  fi
done
shopt -u dotglob nullglob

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
  # Already removed, e.g. by the idle timeout: "config.sh remove" would fail and retry forever
  if [ ! -f .agent ]; then
    return 0
  fi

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
# Disruption protection
##

# The agent runs each job in an "Agent.Worker" process
# The command line of grep itself contains "Agent\.Worker", with the backslash, which does not match
job_running() {
  grep -qs 'Agent\.Worker' /proc/[0-9]*/cmdline
}

# Stop the agent listener once it is removed from the server. It does not always stop by itself: depending on when the
# removal happens, it gets "The signing token has no private key" on its next session request, treats it as retriable and
# retries every 30 seconds forever, and the Pod keeps running.
stop_listener() {
  local cmdline pid
  for cmdline in /proc/[0-9]*/cmdline; do
    if grep -qs 'Agent\.Listener' "$cmdline"; then
      pid="${cmdline#/proc/}"
      pid="${pid%/cmdline}"
      echo "Stopping the agent listener (PID ${pid})"
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
}

# Annotate the Pod with "karpenter.sh/do-not-disrupt" once a job starts, so Karpenter consolidates the nodes of idle agents only
# The Helm chart allows the service account to add this annotation to its own Pod, and nothing else (ValidatingAdmissionPolicy)
# A failure is only reported: on SIGTERM, the agent still waits for the running job before stopping
protect_pod_during_job() {
  local sa_dir=/var/run/secrets/kubernetes.io/serviceaccount
  local host="${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}"
  local port="${KUBERNETES_SERVICE_PORT_HTTPS:-${KUBERNETES_SERVICE_PORT:-443}}"
  local i

  # Same address as the in-cluster configuration of client-go, brackets for an IPv6 address
  if [[ "$host" == *:* ]]; then
    host="[${host}]"
  fi
  local url="https://${host}:${port}/api/v1/namespaces/${AZP_POD_NAMESPACE}/pods/${AZP_POD_NAME}"

  if [ -z "$AZP_POD_NAME" ] || [ -z "$AZP_POD_NAMESPACE" ] || [ ! -r "${sa_dir}/token" ]; then
    write_warning "Cannot protect the Pod during jobs: AZP_POD_NAME, AZP_POD_NAMESPACE or the service account token is missing"
    return
  fi

  until job_running; do
    sleep 1
  done

  for i in 1 2 3 4 5; do
    # Never through the HTTP proxy of the pipelines ("extraEnv"), it cannot reach the cluster API
    if curl -sSf --max-time 10 \
      --noproxy '*' \
      --cacert "${sa_dir}/ca.crt" \
      --header "Authorization: Bearer $(cat "${sa_dir}/token")" \
      --header "Content-Type: application/merge-patch+json" \
      --request PATCH \
      --data '{"metadata":{"annotations":{"karpenter.sh/do-not-disrupt":"true"}}}' \
      --output /dev/null \
      "$url"; then
      echo "Job started, Pod annotated with karpenter.sh/do-not-disrupt"
      return
    fi
    sleep "$i"
  done
  write_warning "Cannot annotate the Pod with karpenter.sh/do-not-disrupt, Karpenter may disrupt it during the job"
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
# Agent configuration
##

write_header "Configuring agent"

cd $(dirname "$0")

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

##
# Agent execution
##

write_header "Running agent"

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
  # Only an idle agent is removed: one that already runs a job would refuse the removal and retry every 15 seconds until
  # the job ends, a config.sh call and a diag log each time. It is removed once the job is done, when the agent stops.
  (sleep "$idle_timeout" && ! job_running && unregister && stop_listener) &
else
  echo "Idle timeout disabled, agent stays registered until it receives a job"
fi
# Protect the Pod from Karpenter consolidation while it runs a job (Helm chart "autoscaling.doNotDisruptDuringJob")
if [ "$AZP_DO_NOT_DISRUPT_DURING_JOB" == "1" ]; then
  protect_pod_during_job &
fi
# Run the agent
bash run-docker.sh "$@" --once &

# Fake the exit code of the agent for the prevent Kubernetes to detect the pod as failed (this is intended)
# See: https://stackoverflow.com/a/62183992/12732154
wait $!

##
# Diagnostics
##

write_header "Printing agent diag logs"

cat $AGENT_DIAGLOGPATH/*.log
