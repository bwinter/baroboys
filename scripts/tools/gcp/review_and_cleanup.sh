#!/usr/bin/env bash
set -euxo pipefail

PROJECT="${PROJECT:-$(gcloud config get-value project 2>/dev/null)}"

if [[ -z "$PROJECT" ]]; then
  echo "ERROR: GCP project not set. Run 'gcloud config set project ...' or export PROJECT."
  exit 1
fi


KEEP_PER_FAMILY=2

echo "Updating \`gcloud\` cloud components"
gcloud components update

echo "=================================================="
echo "📸 Listing all custom images..."
echo '```'
gcloud compute images list \
  --project="$PROJECT" \
  --no-standard-images \
  --format="table[box](name, family, creationTimestamp)" \
  --sort-by="~creationTimestamp" 2>&1
echo '```'

# Clean up per image family — keeps KEEP_PER_FAMILY newest images in each family.
# Image families: core, admin, vrising, barotrauma, etc. (one per Packer layer).
families=$(gcloud compute images list \
  --project="$PROJECT" \
  --no-standard-images \
  --format="value(family)" 2>/dev/null | sort -u)

if [[ -z "$families" ]]; then
  echo "✅ No custom images found."
else
  for family in $families; do
    images=$(gcloud compute images list \
      --project="$PROJECT" \
      --no-standard-images \
      --filter="family=$family" \
      --format="value(name)" \
      --sort-by="~creationTimestamp")

    count=0
    while IFS= read -r img; do
      [[ -z "$img" ]] && continue
      count=$((count + 1))
      if (( count > KEEP_PER_FAMILY )); then
        echo "🗑 Deleting image: $img (family: $family)"
        gcloud compute images delete "$img" --project="$PROJECT" --quiet || \
          echo "❌ Failed to delete $img — skipping."
      fi
    done <<< "$images"

    if (( count <= KEEP_PER_FAMILY )); then
      echo "✅ $family: $count image(s) — no cleanup needed."
    fi
  done

  # Catch orphaned images with no family set
  orphans=$(gcloud compute images list \
    --project="$PROJECT" \
    --no-standard-images \
    --filter="NOT family:*" \
    --format="value(name)" 2>/dev/null || true)

  if [[ -n "$orphans" ]]; then
    echo -e "\n⚠️  Images with no family (orphaned):"
    for img in $orphans; do
      echo "  $img"
    done
    echo "  Delete manually if not needed: gcloud compute images delete <name> --project=$PROJECT"
  fi
fi

# =================== Stopped VMs ===================

echo -e "\n🖥️ Deleting all stopped VMs..."
echo '```'
gcloud compute instances list \
  --project="$PROJECT" \
  --filter="status=TERMINATED" \
  --format="table[box](name, zone, status)" 2>&1
echo '```'

stopped_vms=$(gcloud compute instances list \
  --project="$PROJECT" \
  --filter="status=TERMINATED" \
  --format="csv(name,zone)" 2>/dev/null || true)

if [[ -n "$stopped_vms" ]]; then
  { echo "$stopped_vms" | tail -n +2 || true; } | while IFS=',' read -r name zone; do
    echo "🗑 Deleting stopped VM: $name in $zone"
    gcloud compute instances delete "$name" --zone="$zone" --project="$PROJECT" --quiet || \
      echo "❌ Failed to delete VM $name — skipping."
  done
else
  echo "✅ No stopped VMs found."
fi

# =================== Stale-Resource Probe ===================
# Reports (does not delete) any RUNNING VM older than STALE_VM_HOURS. Smoke tests,
# packer builds, and game sessions normally last minutes-to-a-few-hours. Anything
# older is suspicious and warrants human inspection before deletion.
# Why: orphan VMs are silent — they emit no events, only steady billing. The
# timestamp threshold turns "blindness" into a flag at next cleanup invocation.

STALE_VM_HOURS="${STALE_VM_HOURS:-6}"

echo -e "\n🕰  Stale-resource probe — any RUNNING VM older than ${STALE_VM_HOURS}h..."
echo '```'
gcloud compute instances list \
  --project="$PROJECT" \
  --filter="creationTimestamp<-PT${STALE_VM_HOURS}H AND status=RUNNING" \
  --format="table[box](name, zone.basename(), status, creationTimestamp.date('%Y-%m-%d %H:%M %Z'))" 2>&1
echo '```'
echo "  (informational — review and delete by hand if unexpected)"

# =================== Hung Packer Instances ===================
# Packer instances left RUNNING after a failed/interrupted build are not caught by the
# TERMINATED filter above. They're identifiable by the packer-* naming convention.

echo -e "\n🔨 Looking for hung Packer build instances (status=RUNNING, name~packer-)..."
echo '```'
gcloud compute instances list \
  --project="$PROJECT" \
  --filter="name~^packer- AND status=RUNNING" \
  --format="table[box](name, zone, status, creationTimestamp)" 2>&1
echo '```'

packer_vms=$(gcloud compute instances list \
  --project="$PROJECT" \
  --filter="name~^packer- AND status=RUNNING" \
  --format="csv(name,zone)" 2>/dev/null || true)

if [[ -n "$packer_vms" ]]; then
  { echo "$packer_vms" | tail -n +2 || true; } | while IFS=',' read -r name zone; do
    echo "🗑 Deleting hung Packer instance: $name in $zone"
    gcloud compute instances delete "$name" --zone="$zone" --project="$PROJECT" --quiet || \
      echo "❌ Failed to delete $name — skipping."
  done
else
  echo "✅ No hung Packer instances found."
fi

# =================== Disks ===================

echo -e "\n📦 Looking for orphaned Packer-created disks..."
echo '```'
gcloud compute disks list \
  --project="$PROJECT" \
  --filter="name~^packer-" \
  --format="table[box](name, zone.basename(), users)" 2>&1
echo '```'

disk_csv=$(gcloud compute disks list \
  --project="$PROJECT" \
  --filter="name~^packer-" \
  --format="csv(name,zone.basename(),users)")

{ echo "$disk_csv" | tail -n +2 || true; } | while IFS=',' read -r name zone users; do
  if [[ -z "$users" || "$users" == "[]" ]]; then
    echo "🗑 Deleting disk $name in zone $zone..."
    gcloud compute disks delete "$name" --zone="$zone" --project="$PROJECT" --quiet || \
      echo "❌ Failed to delete $name — skipping."
  else
    echo "❌ Skipping disk $name — still in use by $users"
  fi
done

# =================== Snapshots ===================

echo -e "\n📼 Deleting all unused snapshots..."
echo '```'
gcloud compute snapshots list \
  --project="$PROJECT" \
  --format="table[box](name, creationTimestamp, diskSizeGb)" 2>&1
echo '```'

snapshot_names=$(gcloud compute snapshots list \
  --project="$PROJECT" \
  --format="value(name)")

if [[ -n "$snapshot_names" ]]; then
  for snap in $snapshot_names; do
    echo "🗑 Deleting snapshot: $snap"
    gcloud compute snapshots delete "$snap" --project="$PROJECT" --quiet || \
      echo "❌ Failed to delete snapshot $snap — skipping."
  done
else
  echo "✅ No snapshots found."
fi

# =================== External IPs ===================

echo -e "\n🌐 Releasing RESERVED but unused static IPs..."
PRESERVED_STATIC_IP="${STATIC_IP_NAME:-baroboys-ip}"
echo '```'
gcloud compute addresses list \
  --project="$PROJECT" \
  --filter="status=RESERVED" \
  --format="table[box](name, address, status, region)" 2>&1
echo '```'

ip_csv=$(gcloud compute addresses list \
  --project="$PROJECT" \
  --filter="status=RESERVED" \
  --format="csv(name,region,address)")

{ echo "$ip_csv" | tail -n +2 || true; } | while IFS=',' read -r name region address; do
  if [[ "$name" == "$PRESERVED_STATIC_IP" ]]; then
    echo "🔒 Preserving shared static IP: $name ($region)"
    continue
  fi
  echo "🗑 Releasing static IP: $name ($address) in $region"
  gcloud compute addresses delete "$name" --region="$region" --project="$PROJECT" --quiet || \
    echo "❌ Failed to release $name — skipping."
done


# =================== Empty GCS Buckets ===================


# The save-backup bucket is empty most of the time (its recent/ objects expire
# after 3 days) and the VM's shutdown backup fails without it, so it is kept by
# name, like the shared static IP above. EXTRA_PRESERVED_BUCKETS (space-separated)
# adds names to keep; it never replaces these two.
PRESERVED_BUCKETS="${SAVE_BACKUP_BUCKET:-${PROJECT}-baroboys-save-backups} tf-state-baroboys ${EXTRA_PRESERVED_BUCKETS:-}"

echo -e "\n🪣 Deleting empty GCS buckets..."
bucket_names=$(gsutil ls -p "$PROJECT" 2>/dev/null || true)

if [[ -n "$bucket_names" ]]; then
  for bucket in $bucket_names; do
    bucket_name="${bucket#gs://}"
    bucket_name="${bucket_name%/}"
    if [[ " $PRESERVED_BUCKETS " == *" $bucket_name "* ]]; then
      echo "🔒 Preserving bucket: $bucket"
    elif [[ -n "$(gsutil ls "${bucket}")" ]]; then
      echo "❌ Skipping non-empty bucket: $bucket"
    else
      echo "🗑 Deleting empty bucket: $bucket"
      gsutil rb "$bucket" || echo "❌ Failed to delete bucket $bucket — skipping."
    fi
  done
else
  echo "✅ No GCS buckets found."
fi

# =================== VPC Networks ===================

echo -e "\n🕸️ Deleting custom VPC networks..."
echo '```'
gcloud compute networks list \
  --project="$PROJECT" \
  --filter="NOT autoCreateSubnetworks:true" \
  --format="table[box](name, subnetworks)" 2>&1
echo '```'

vpc_csv=$(gcloud compute networks list \
  --project="$PROJECT" \
  --filter="NOT autoCreateSubnetworks:true" \
  --format="csv(name)")

{ echo "$vpc_csv" | tail -n +2 || true; } | while IFS=',' read -r netname; do
  echo "🗑 Deleting VPC network: $netname"
  gcloud compute networks delete "$netname" --project="$PROJECT" --quiet || \
    echo "❌ Failed to delete network $netname — skipping."
done

echo -e "\n✅ Full cleanup complete."
