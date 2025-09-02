#!/bin/bash

# =============================================================================
# analyze_log_duration.sh (v2)
#
# Description: This script parses spidr's docker logs based on a "bottom-up"
#              search logic. It first finds the latest workflow stop record,
#              then searches upwards for the matching start record, calculates
#              the duration, and exposes it as a Prometheus metric.
#
# =============================================================================

set -o pipefail

# --- Configuration ---
# This section should be modified to match your environment.

# The log file path where spidr docker logs are redirected.
LOG_FILE="/var/log/spidr.log"

# The unique text patterns that identify the start and end of the task.
START_PATTERN='^^^^^^^^^^^^Workflow Starts^^^^^^^^^^^^'
END_PATTERN='------Workflow Stopped'

# Directory for node_exporter textfile collector.
OUTPUT_DIR="./textfile_collector"

# The final metrics file.
PROM_FILE="${OUTPUT_DIR}/workflow_duration_stats.prom"

# --- Script Body ---

# Start docker logs collection if not already running
if ! pgrep -f "docker logs -f spidr" >/dev/null 2>&1; then
    echo "Starting log collection: docker logs -f spidr > /var/log/spidr.log 2>&1"
    docker logs -f spidr > /var/log/spidr.log 2>&1 &
fi

# Ensure output directory exists
mkdir -p "${OUTPUT_DIR}"



# Check if the log file exists and is readable
if [ ! -r "${LOG_FILE}" ]; then
    echo "# Log file not found or not readable: ${LOG_FILE}" > "${PROM_FILE}"
    exit 1
fi

# --- Core logic to find the pair from the bottom up ---

end_timestamp=""
start_timestamp=""

# Use tac to read the file line-by-line in reverse, which is more efficient.
while IFS= read -r line; do
    # If we haven't found the end_timestamp yet, look for the end_pattern.
    if [ -z "$end_timestamp" ]; then
        if [[ "$line" == *"$END_PATTERN"* ]]; then
            # Found it! Extract the timestamp (first 2 fields).
            end_timestamp=$(echo "$line" | awk '{print $1 " " $2}')
            continue # Continue the loop to find the start_timestamp.
        fi
    # If we have the end_timestamp, we now only care about the start_pattern.
    else
        if [[ "$line" == *"$START_PATTERN"* ]]; then
            # Found the matching start_timestamp!
            start_timestamp=$(echo "$line" | awk '{print $1 " " $2}')
            break # Task complete, break the loop.
        fi
    fi
done < <(tac "${LOG_FILE}")

# --- Data Validation and Calculation ---

# If a complete start/end pair was not found in the file, exit.
if [ -z "$start_timestamp" ] || [ -z "$end_timestamp" ]; then
    echo "# No complete start/end pair found in ${LOG_FILE}" > "${PROM_FILE}"
    exit 0
fi

# Convert timestamp strings to Unix epoch seconds with nanoseconds for precise calculation.
START_SECONDS=$(date -d "${start_timestamp}" +%s.%N)
END_SECONDS=$(date -d "${end_timestamp}" +%s.%N)

# Calculate the precise duration of the workflow execution using awk.
DURATION=$(awk "BEGIN {print ${END_SECONDS} - ${START_SECONDS}}")

# --- Generate Prometheus Metrics File ---

TMP_FILE=$(mktemp)
trap 'rm -f "${TMP_FILE}"' EXIT

cat <<EOF > "${TMP_FILE}"
# HELP custom_workflow_execution_duration_seconds The execution duration of the spidr workflow in seconds.
# TYPE custom_workflow_execution_duration_seconds gauge
EOF

# We have no extra labels here, but they can be added if needed (e.g., hostname).
printf "custom_workflow_execution_duration_seconds %s\n" "${DURATION}" >> "${TMP_FILE}"

mv "${TMP_FILE}" "${PROM_FILE}"

chmod 644 "${PROM_FILE}"
echo "Successfully generated workflow execution duration metric. Duration: ${DURATION}s"