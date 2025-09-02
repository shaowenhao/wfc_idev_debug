#!/bin/bash

# =============================================================================
# get_thread_stats.sh
#
# Description: A script to collect CPU, Memory, and I/O statistics for
#              threads of a specified process and expose them as Prometheus
#              metrics for the node_exporter textfile collector.
#
# =============================================================================

set -o pipefail

# --- Configuration ---
# The pattern used by pgrep to find the target process(es).
# This should be specific enough to uniquely identify your target.
# Taken from your process-exporter-config.yml
PROCESS_NAME_PATTERN="/spidr/dist/orchestrator-process/index"

# Directory for node_exporter textfile collector.
# This path must match the volume mount in your docker-compose.yml.
OUTPUT_DIR="./textfile_collector"

# The final metrics file.
PROM_FILE="${OUTPUT_DIR}/thread_stats.prom"

# --- Script Body ---

# Ensure output directory exists
mkdir -p "${OUTPUT_DIR}"

# Check for pgrep command
if ! command -v pgrep &> /dev/null; then
    echo "ERROR: pgrep command not found. Please install procps." >&2
    exit 1
fi



# Get the system's clock tick rate (jiffies per second)
CLK_TCK=$(getconf CLK_TCK)
if ! [[ "${CLK_TCK}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Could not determine system clock tick (CLK_TCK)." >&2
    exit 1
fi

# Find the PID(s) of the target process
PIDS=$(pgrep -f "${PROCESS_NAME_PATTERN}")

if [ -z "${PIDS}" ]; then
    # If no process is found, we can either output nothing or ensure
# the prom file is empty to remove old metrics.
    echo "# No processes found matching pattern: ${PROCESS_NAME_PATTERN}" > "${PROM_FILE}"
    exit 0
fi

# Temporary file for atomic update
TMP_FILE=$(mktemp)
trap 'rm -f "${TMP_FILE}"' EXIT

# Metric headers
cat <<EOF > "${TMP_FILE}"
# HELP custom_thread_cpu_seconds_total Total CPU time spent by a thread in seconds.
# TYPE custom_thread_cpu_seconds_total counter
# HELP custom_thread_read_bytes_total Total bytes read by a thread.
# TYPE custom_thread_read_bytes_total counter
# HELP custom_thread_write_bytes_total Total bytes written by a thread.
# TYPE custom_thread_write_bytes_total counter
# HELP custom_thread_process_memory_rss_bytes Resident Set Size (RSS) memory of the parent process.
# TYPE custom_thread_process_memory_rss_bytes gauge
EOF

# Loop through each found PID
for PID in ${PIDS}; do
    # Check if the process directory still exists
    if [ ! -d "/proc/${PID}" ]; then
        continue
    fi

    # Get process-level information
    COMM=$(cat "/proc/${PID}/comm" | tr -d '[:space:]')
    # VmRSS is in kB, convert to bytes
    MEM_RSS_KB=$(grep 'VmRSS:' "/proc/${PID}/status" | awk '{print $2}')
    MEM_RSS_BYTES=$((MEM_RSS_KB * 1024))
    # Get full command line, replace nulls with spaces, and escape for Prometheus
    CMDLINE=$(tr '\0' ' ' < "/proc/${PID}/cmdline" | sed 's/"/\\"/g')

    # Loop through each thread (task) of the process
    for TID in $(ls "/proc/${PID}/task/"); do
        # Check if the thread directory still exists
        if [ ! -d "/proc/${PID}/task/${TID}" ]; then
            continue
        fi

        # Get thread-specific name
        THREAD_NAME=$(cat "/proc/${PID}/task/${TID}/comm" | tr -d '[:space:]')

        # Construct common labels for this thread, now with more details and correct quoting
        LABELS="process_name=\"${COMM}\",pid=\"${PID}\",tid=\"${TID}\",thread_name=\"${THREAD_NAME}\",cmdline=\"${CMDLINE}\""

        # --- CPU Metrics ---
        # From /proc/[pid]/task/[tid]/stat
        # 14. utime - CPU time spent in user code, measured in clock ticks.
        # 15. stime - CPU time spent in kernel code, measured in clock ticks.
        CPU_STATS=$(cat "/proc/${PID}/task/${TID}/stat" 2>/dev/null)
        if [ -n "${CPU_STATS}" ]; then
            UTIME=$(echo "${CPU_STATS}" | awk '{print $14}')
            STIME=$(echo "${CPU_STATS}" | awk '{print $15}')
            TOTAL_TICKS=$((UTIME + STIME))
            # Calculate total CPU time in seconds (floating-point) using awk.
            CPU_SECONDS_TOTAL=$(awk "BEGIN {printf \"%.2f\", ${TOTAL_TICKS} / ${CLK_TCK}}")

            printf "custom_thread_cpu_seconds_total{%s} %s\n" \
                "${LABELS}" "${CPU_SECONDS_TOTAL}" >> "${TMP_FILE}"
        fi

        # --- I/O Metrics ---
        # From /proc/[pid]/task/[tid]/io (requires root privileges)
        if [ -r "/proc/${PID}/task/${TID}/io" ]; then
            # Use awk directly to get the values, then sed to remove any non-numeric characters
            READ_BYTES=$(awk '/read_bytes:/ {print $2}' "/proc/${PID}/task/${TID}/io" 2>/dev/null | head -n 1 | sed 's/[^0-9]//g')
            WRITE_BYTES=$(awk '/write_bytes:/ {print $2}' "/proc/${PID}/task/${TID}/io" 2>/dev/null | head -n 1 | sed 's/[^0-9]//g')

            # Ensure bytes are numbers, default to 0 if empty
            READ_BYTES=${READ_BYTES:-0}
            WRITE_BYTES=${WRITE_BYTES:-0}

            printf "custom_thread_read_bytes_total{%s} %s\n" \
                "${LABELS}" "${READ_BYTES}" >> "${TMP_FILE}"
            printf "custom_thread_write_bytes_total{%s} %s\n" \
                "${LABELS}" "${WRITE_BYTES}" >> "${TMP_FILE}"
        fi

        # --- Memory Metric ---
        # Note: Memory is shared across all threads of a process.
        # We report the parent process's RSS memory as a label for each thread.
        printf "custom_thread_process_memory_rss_bytes{%s} %s\n" \
            "${LABELS}" "${MEM_RSS_BYTES}" >> "${TMP_FILE}"

    done
done


# Atomic move to make the file available to node_exporter
mv "${TMP_FILE}" "${PROM_FILE}"
chmod 644 "${PROM_FILE}"

echo "Successfully generated thread metrics for PID(s): ${PIDS}"
