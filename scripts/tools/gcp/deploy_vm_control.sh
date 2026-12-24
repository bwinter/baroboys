#!/usr/bin/env bash
set -euo pipefail

PROJECT="${PROJECT:-$(gcloud config get-value project 2>/dev/null)}"
REGION="${REGION:-us-west1}"
SERVICE_NAME="${VM_CONTROL_SERVICE:-vm-control}"
SA_EMAIL="vm-control@${PROJECT}.iam.gserviceaccount.com"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# Discord's public key and IDs are configuration, not secrets. The bot token is
# only needed by the separate command-registration script.
source "$REPO_ROOT/scripts/tools/discord/config.sh"

if [[ -z "$PROJECT" ]]; then
  echo "ERROR: GCP project not set. Run 'gcloud config set project ...' or export PROJECT."
  exit 1
fi

CALLER="$(gcloud config get-value account 2>/dev/null)"
# Google accounts allowed to call the manual /v1 routes, which the app checks
# itself (--allow-unauthenticated below is needed for Discord and makes Cloud
# Run's own invoker check accept everyone). Defaults to the deploying account;
# `;`-separate more accounts to add them.
VM_CONTROL_OPERATOR_EMAILS="${VM_CONTROL_OPERATOR_EMAILS:-$CALLER}"

# --set-env-vars below replaces every variable on the service, so a value set
# there by hand is gone after the next deploy. Optional settings pass through
# here instead, and only when set: an empty value would override the app's default.
OPTIONAL_ENV=""
if [[ -n "${VM_CONTROL_OPERATOR_AUDIENCE:-}" ]]; then
  OPTIONAL_ENV+=",VM_CONTROL_OPERATOR_AUDIENCE=$VM_CONTROL_OPERATOR_AUDIENCE"
fi

# --no-cpu-throttling: the app answers Discord first and queues the work on a
# thread afterwards (dispatch_discord_task in app.py), and that thread only runs
# if the instance keeps its CPU once the response is sent. Billing becomes per
# instance lifetime: an idle instance still shuts down within 15 minutes of its
# last request, and 240,000 vCPU-seconds a month are free.
gcloud run deploy "$SERVICE_NAME" --project="$PROJECT" --region="$REGION" \
  --source="$REPO_ROOT/cloud_run/vm_control" --service-account="$SA_EMAIL" \
  --set-env-vars="GCP_PROJECT=$PROJECT,DISCORD_PUBLIC_KEY=$DISCORD_PUBLIC_KEY,DISCORD_ALLOWED_LOCATIONS=$DISCORD_ALLOWED_LOCATIONS,VM_ADMIN_URL=$VM_ADMIN_URL,DISCORD_APPLICATION_ID=$DISCORD_APPLICATION_ID,TASKS_LOCATION=$REGION,TASKS_QUEUE=vm-control,TASK_SERVICE_ACCOUNT=$SA_EMAIL,VM_CONTROL_OPERATOR_EMAILS=$VM_CONTROL_OPERATOR_EMAILS,DISCORD_ADMIN_CONTACT=$DISCORD_ADMIN_CONTACT$OPTIONAL_ENV" \
  --allow-unauthenticated --no-cpu-throttling --quiet

if [[ "$CALLER" == *@* ]]; then
  if [[ "$CALLER" == *gserviceaccount.com ]]; then
    MEMBER="serviceAccount:$CALLER"
  else
    MEMBER="user:$CALLER"
  fi
  gcloud run services add-iam-policy-binding "$SERVICE_NAME" --project="$PROJECT" \
    --region="$REGION" --member="$MEMBER" --role=roles/run.invoker --quiet
fi

URL="$(gcloud run services describe "$SERVICE_NAME" --project="$PROJECT" --region="$REGION" \
  --format='value(status.url)')"
echo "✅ VM control deployed: $URL"
