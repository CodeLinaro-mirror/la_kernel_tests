#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0

# Common Script Library for kernel test tools

# --- Include Guard ---
# Prevents the library from being sourced multiple times.

if [[ -n "${__COMMON_LIB_SOURCED__:-}" ]]; then
    return 0
fi
readonly __COMMON_LIB_SOURCED__=1

# --- Exit Codes & Status Constants ---
# Standard exit codes
readonly EXIT_SUCCESS=0
readonly EXIT_FAILURE=1
readonly EXIT_SETUP_FAILED=255
# Matches the convention of GNU coreutils 'timeout', which exits 124 when the
# command times out (and 128+SIGKILL=137 when --kill-after has to step in).
readonly EXIT_TIMEOUT=124

# Test specific status codes (aliases for readability)
readonly TEST_PASSED=0
readonly TEST_FAILED=1

# --- Timeout Defaults ---
# Deliberately NOT readonly: callers (and the environment) may tune these.
# Every value is a GNU 'timeout' DURATION string (e.g. '5s', '30m', '3h').
TIMEOUT_KILL_GRACE="${TIMEOUT_KILL_GRACE:-10s}"       # SIGTERM -> SIGKILL grace
DEFAULT_ADB_TIMEOUT="${DEFAULT_ADB_TIMEOUT:-5s}"      # single adb query
DEFAULT_FASTBOOT_TIMEOUT="${DEFAULT_FASTBOOT_TIMEOUT:-15s}"  # single fastboot query
DEFAULT_FLASH_TIMEOUT="${DEFAULT_FLASH_TIMEOUT:-30m}" # whole flash_device.sh run
DEFAULT_TEST_TIMEOUT="${DEFAULT_TEST_TIMEOUT:-3h}"    # whole atest run
# Whole launch_cvd.sh run. This is the virtual device counterpart of
# DEFAULT_FLASH_TIMEOUT and, like it, is a backstop rather than a budget.
# A healthy Cuttlefish launch was measured at 5 to 6 minutes, but the timings
# swing widely: waiting for the SSH server alone ranged from 27 to 200 seconds
# across three runs. 30 minutes leaves room for a bad day while still ending a
# launch that will clearly never finish.
DEFAULT_LAUNCH_TIMEOUT="${DEFAULT_LAUNCH_TIMEOUT:-30m}"
# How long to keep waiting for a device to show up, and how often to re-check.
# A bridged device (Pontis) can take tens of seconds to reappear after a reboot.
DEFAULT_DEVICE_WAIT_TIMEOUT="${DEFAULT_DEVICE_WAIT_TIMEOUT:-3m}"
DEFAULT_DEVICE_POLL_INTERVAL="${DEFAULT_DEVICE_POLL_INTERVAL:-5s}"
# Talking to acloud about existing instances. Listing is a quick metadata
# lookup; deleting has to tear a cloud instance down, so it gets far longer.
# Both are bounded because acloud makes SSH calls that have no timeout of their
# own, and cleanup must never be the thing that hangs a run.
DEFAULT_ACLOUD_QUERY_TIMEOUT="${DEFAULT_ACLOUD_QUERY_TIMEOUT:-60s}"
DEFAULT_ACLOUD_DELETE_TIMEOUT="${DEFAULT_ACLOUD_DELETE_TIMEOUT:-10m}"

# --- How run_with_timeout reacts to signals ---
# Deliberately NOT readonly either. See run_with_timeout() for the behaviour.
#
# RWT_SIGNAL_HOOK  Name of a function to call when a signal arrives while a
#                  command is running, so that the caller can tell the user
#                  what is happening: <hook> <signal> <action>. <action> is
#                    stop     the signal is about to be passed on to the command
#                    kill     the command is about to be killed
#                    suspend  the command has been frozen (Ctrl+Z)
#                    resume   the command has been continued
#                  The hook's return status is ignored. Empty by default, so
#                  nothing is printed. A hook has to print to stderr: it also
#                  runs inside $( ... ), where stdout is the caller's value.
# RWT_REPEAT_MS    A signal repeated within this many milliseconds is taken to
#                  be the same key press arriving twice.
RWT_SIGNAL_HOOK=""
RWT_REPEAT_MS="${RWT_REPEAT_MS:-300}"

# --- Constants ---
readonly FETCH_SCRIPT_PATH_IN_REPO="kernel/tests/tools/fetch_artifact.sh"
readonly KERNEL_JDK_PATH="prebuilts/jdk/jdk11/linux-x86"
readonly LOCAL_JDK_PATH="/usr/local/buildtools/java/jdk11"
readonly PLATFORM_JDK_PATH="prebuilts/jdk/jdk21/linux-x86"
readonly DEFAULT_BUILD_CHECKER=/google/data/ro/projects/android/ab
readonly DEFAULT_FETCH_ARTIFACT="/google/data/ro/projects/android/fetch_artifact"

# --- BinFS ---
readonly COMMON_LIB_CL_FLASH_CLI="/google/bin/releases/android/flashstation/cl_flashstation"
readonly COMMON_LIB_LOCAL_FLASH_CLI="/google/bin/releases/android/flashstation/local_flashstation"

# --- Download Path ---
if [[ -d "/tmp" ]]; then
    readonly DOWNLOAD_PATH="/tmp/kernel_tests_downloads"
elif [[ -d "$HOME/Downloads" ]]; then
    readonly DOWNLOAD_PATH="$HOME/Downloads/kernel_tests_downloads"
else
    readonly DOWNLOAD_PATH="$PWD/out/kernel_tests_downloads"
fi

# --- Device artifacts ----
readonly DEVICE_DIR="$DOWNLOAD_PATH/device_dir"
readonly VENDOR_KERNEL_DIR="$DOWNLOAD_PATH/vendor_kernel_dir"
readonly KERNEL_DIR="$DOWNLOAD_PATH/kernel_dir"
readonly GSI_DIR="$DOWNLOAD_PATH/gsi_dir"
readonly TRADEFED_DIR="$DOWNLOAD_PATH/tradefed_dir"

# --- Internal State Flags ---
__COMMON_LIB_NO_TPUT__="" # Flag set if tput is unavailable

# --- Dependency Checks ---
if ! command -v tput &> /dev/null; then
    echo "[WARN] common_lib.sh: Command 'tput' not found. Colored output disabled." >&2
    __COMMON_LIB_NO_TPUT__=1
fi

if ! command -v repo &> /dev/null; then
    echo "[ERROR] common_lib.sh: Required command 'repo' not found. This library needs 'repo'." >&2
    return $EXIT_FAILURE
fi

if ! command -v date &> /dev/null; then
    echo "[ERROR] common_lib.sh: Required command 'date' not found. Timestamping will fail." >&2
    return $EXIT_FAILURE
fi

if ! command -v timeout &> /dev/null; then
    echo "[ERROR] common_lib.sh: Required command 'timeout' (coreutils) not found. \
run_with_timeout() and every adb/fastboot guard depend on it." >&2
    return $EXIT_FAILURE
fi

# --- Color Constants ---
# Initialize empty, setup if tput exists and stdout is a terminal.
BLUE=""
BOLD=""
END=""
GREEN=""
ORANGE=""
RED=""
YELLOW=""
if [[ -z "$__COMMON_LIB_NO_TPUT__" && -t 1 ]]; then
    BLUE=$(tput setaf 4 2>/dev/null)
    BOLD=$(tput bold 2>/dev/null)
    END=$(tput sgr0 2>/dev/null)
    GREEN=$(tput setaf 2 2>/dev/null)
    ORANGE=$(tput setaf 208 2>/dev/null || tput setaf 3 2>/dev/null) # Fallback orange
    RED=$(tput setaf 198 2>/dev/null || tput setaf 1 2>/dev/null)    # Fallback red
    YELLOW=$(tput setaf 3 2>/dev/null)

    # Basic check if tput commands worked (might fail on minimal terminals)
    if [[ -z "$BLUE" || -z "$BOLD" || -z "$END" ]]; then
        echo "[WARN] common_lib.sh: tput commands failed to set colors properly. Disabling colors." >&2
        BLUE="" BOLD="" END="" GREEN="" ORANGE="" RED="" YELLOW=""
    fi
fi
# Make color variables readonly after setting
readonly BLUE BOLD END GREEN ORANGE RED YELLOW

# --- Internal Helper ---

function _timestamp() {
    local ts=""
    ts=$(date +"%Y-%m-%d %H:%M:%S")
    if ts=$(date +"%Y-%m-%d %H:%M:%S" 2>/dev/null); then
        printf "%s" "$ts"
        return $EXIT_SUCCESS
    else
        # If date command fails entirely
        printf "TIMESTAMP_ERR" >&2 # Avoid calling log_error to prevent recursion
        return $EXIT_FAILURE
    fi
}

function _print_log() {
    local log_level="$1"
    local color_code="$2"
    local message="$3"
    local exit_code="${4:-}" # Optional exit code for context
    local external_frame_hint="${5:-}"
    local timestamp
    timestamp=$(_timestamp) || timestamp="TIMESTAMP_ERR"

    local frame_to_report # This will hold the final frame number for 'caller'
    if [[ -n "$external_frame_hint" && "$external_frame_hint" =~ ^[0-9]+$ ]]; then
        # If an explicit frame hint is provided and is a number, use it directly.
        frame_to_report="$external_frame_hint"
    else
        frame_to_report=1
        if [[ -n "$external_frame_hint" && ! "$external_frame_hint" =~ ^[0-9]+$ ]]; then
            echo "[WARN] common_lib.sh: Invalid external_frame_hint '$external_frame_hint' provided to _print_log. Using default frame 1." >&2
        fi
    fi

    # Get caller info (line, function, script) - 'caller 1' gets info about the caller of log_info/warn/error
    local caller_info
    caller_info=$(caller "$frame_to_report" 2>/dev/null) || caller_info="? <unknown> <unknown>"

    # Simple parsing of caller output (e.g., "123 my_func ./script.sh")
    local caller_line="" caller_function="" caller_path="" caller_file="" context_info=""
    if read -r caller_line caller_function caller_path <<< "$caller_info"; then
        caller_file=$(basename "$caller_path")
        context_info="$caller_file:$caller_line ($caller_function)"
    else
        context_info="${caller_info}" # Fallback if parsing fails
    fi

    # Format: TIMESTAMP LEVEL [script:line (function)]: Message
    local log_prefix="${timestamp} ${log_level}"
    local full_message_prefix="[${log_prefix} ${context_info}]: "
    local full_message_suffix=""

    # Append exit code context for errors if provided and non-zero
    if [[ "$log_level" == "ERROR" && -n "$exit_code" ]] && (( exit_code != 0 )); then
        # Append color codes carefully around the exit code part
        full_message_suffix=" (${BOLD}Exit Code ${exit_code}${END}${color_code})${END}"
    fi

    # Determine output fd (stderr for WARN/ERROR). Duplicating the fd instead of
    # redirecting to /dev/std* is required: '> /dev/stdout' re-opens the target
    # with O_TRUNC, which wipes the whole file when output is redirected to one.
    local output_fd=2
    if [[ "$log_level" == "INFO" ]]; then
        output_fd=1
    fi

    # Print using printf with %s for the message to handle special characters safely
    # Structure: ColorStart Prefix Message Suffix ColorEnd Newline
    printf "%s%s%s%s%s\n" "${full_message_prefix}" "${color_code}" "$message" "${full_message_suffix}" "${END}" >&"$output_fd"
}

# --- Public API Functions ---

function log_info() {
    _print_log "INFO" "${GREEN}" "$1"
}

# Accepts an optional second argument for context (e.g., an exit code).
# Returns EXIT_SUCCESS (warnings don't indicate function failure).
function log_warn() {
    local message="$1"
    local exit_code="${2:-}" # Optional context code
    _print_log "WARN" "${ORANGE}" "$message" "$exit_code"
    return $EXIT_SUCCESS
}


# Does NOT exit the script.
# The caller should check the return status of functions using log_error.
function log_error() {
    local message="$1"
    local exit_code="${2:-$EXIT_FAILURE}" # defaults to EXIT_FAILURE
    local caller_frame_offset="${3:-}" # Default to empty, _print_log handles the default logic
    _print_log "ERROR" "${RED}" "$message" "$exit_code" "$caller_frame_offset"
    # Indicate that an error occurred via return status, but don't exit.
    if [[ "$exit_code" =~ ^[0-9]+$ ]]; then
        return "$exit_code"
    else
        return $EXIT_FAILURE # Default failure code if provided one was non-numeric
    fi
}

function check_command() {
    local cmd="$1"
    if [[ -z "$cmd" ]]; then
        log_error "Usage: check_command <cmd>"
        return $EXIT_FAILURE
    fi

    if command -v "$cmd" &> /dev/null; then
        return $EXIT_SUCCESS
    else
        return $EXIT_FAILURE
    fi
}

# Usage: check_commands_available "cmd1" "cmd2" ...
function check_commands_available() {
    local -a commands_to_check=("$@")
    if (( ${#commands_to_check[@]} == 0 )); then
        log_warn "No commands provided to check_commands_available."
        return $EXIT_SUCCESS # Nothing to check
    fi

    local all_available=true
    local -a unavailable_commands=()
    local cmd

    for cmd in "${commands_to_check[@]}"; do
        if ! check_command "$cmd"; then
            all_available=false
            unavailable_commands+=("'$cmd'")
        fi
    done

    if "$all_available"; then
        return $EXIT_SUCCESS
    else
        local unavailable_list
        unavailable_list=$(printf "%s, " "${unavailable_commands[@]}")
        unavailable_list=${unavailable_list%, } # Remove trailing comma and space
        log_error "The following required commands are not available: ${unavailable_list}" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi
}

function find_repo_root() {
    local start_dir="${1:-$PWD}"
    local current_dir

    # Resolve potential ~ and relative paths to absolute, physical path (-P)
    # Use '--' to handle start_dir potentially starting with '-'
    if ! current_dir=$(cd -- "$start_dir" &>/dev/null && pwd -P); then
        log_error "Invalid or inaccessible starting directory: '$start_dir'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    # Search upwards for .repo directory, stopping at root '/'
    while [[ "$current_dir" != "/" && ! -d "${current_dir}/.repo" ]]; do
        current_dir=$(dirname -- "$current_dir")
    done

    # Check if found (must have .repo and not be the filesystem root itself)
    if [[ -d "${current_dir}/.repo" && "$current_dir" != "/" ]]; then
        printf "%s\n" "$current_dir" # Print the found path to stdout
        return $EXIT_SUCCESS
    fi

    log_warn "No .repo directory found in or above: '$start_dir'" $EXIT_FAILURE
    return $EXIT_FAILURE
}

function go_to_repo_root() {
    local start_dir="${1:-$PWD}"
    local repo_root
    local cd_status

    log_info "Attempting to find repo root from '${start_dir}'"

    # Call find_repo_root, capture its output (the path) and exit status
    # Use process substitution or command substitution carefully
    if ! repo_root=$(find_repo_root "$start_dir"); then
        log_error "Failed to find repo root directory. Cannot change directory." $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ -z "$repo_root" ]]; then
        # Should not happen if find_repo_root returns EXIT_SUCCESS, but good safety check
        log_error "find_repo_root succeeded but returned an empty path. Cannot change directory." $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ $(pwd) == "$repo_root" ]]; then
        log_info "The current directory is already the repo root: $PWD"
    else
        # Only log and change directory if we are not already in the repo root
        log_info "Repo root found: '${repo_root}'. Changing directory..."

        cd -- "$repo_root" &>/dev/null
        cd_status=$?
        if (( cd_status != 0 )); then
            log_error "Failed to change directory to: '${repo_root}'" "$cd_status"
            return "$cd_status"
        fi
        log_info "Successfully changed directory to repo root: $PWD"
        return $EXIT_SUCCESS
    fi
}

function is_in_repo_workspace() {
    local check_path="${1:-$PWD}"
    local resolved_path

    if ! resolved_path=$(cd -- "$check_path" &>/dev/null && pwd -P); then
        log_error "Invalid or inaccessible directory for repo check: '$check_path'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    # Run 'repo list' in a subshell to avoid affecting the main script's directory
    # and to capture stderr in case of repo tool issues. Redirect stdout to /dev/null.
    local repo_output repo_status
    repo_output=$( (cd -- "$resolved_path" && repo list) 2>&1 >/dev/null )
    repo_status=$?

    if (( repo_status != 0 )); then
        # Log detailed warning including repo command output for debugging
        log_warn "'repo list' command failed (exit code $repo_status) in '$resolved_path'. Not a repo workspace or repo tool issue? Output: ${repo_output}" "$repo_status"
    fi
    return $repo_status
}

function is_repo_root_dir() {
    local root_path="$1"
    local resolved_path

    if [[ -z "$root_path" ]]; then
        log_error "Usage: is_repo_root_dir <path>" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    # Resolve path robustly first
    if ! resolved_path=$(cd -- "$root_path" &>/dev/null && pwd -P); then
        # Log as warning because non-existence isn't strictly an error in logic, just a state.
        log_warn "Directory does not exist or is inaccessible: '$root_path'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ ! -d "${resolved_path}/.repo" ]]; then
        log_warn "Directory exists but is missing '.repo' subdirectory: '${resolved_path}'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if is_in_repo_workspace "$resolved_path"; then
        # Both .repo exists and 'repo list' works
        log_info "Confirmed valid repo root directory: '$resolved_path'"
        return $EXIT_SUCCESS
    else
        log_error "Directory '${resolved_path}' contains '.repo' but 'repo list' failed. May be an incomplete or corrupted checkout." $EXIT_FAILURE
        return $EXIT_FAILURE
    fi
}

function is_platform_repo() {
    local repo_path="$1"
    local resolved_path

    if [[ -z "$repo_path" ]]; then
        log_error "Usage: is_platform_repo <path>" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if ! is_repo_root_dir "$repo_path"; then
        log_error "'$repo_path' is not a valid repo root directory." $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    resolved_path=$(cd -- "$repo_path" &>/dev/null && pwd -P) # Should succeed if is_repo_root_dir passed
    local output repo_status
    # Run in a subshell to cd safely and capture output/errors
    output=$( (cd -- "$resolved_path" && repo list -p) 2>&1 )
    repo_status=$?

    if (( repo_status != 0 )); then
        log_error "'repo list -p' failed in '${resolved_path}' (Exit Code $repo_status):$(printf '\n%s' "$output")" "$repo_status"
        return $EXIT_FAILURE
    fi

    # --- Heuristic Check ---
    # This check assumes common Android platform structure.
    # It might need adjustment if the platform layout changes significantly.
    log_info "Applying heuristic check based on 'repo list -p' output..."
    if [[ "$output" != *"build/make"* && "$output" != *"build/soong"* ]]; then
        log_warn "Directory '${resolved_path}' may not be an Android Platform repository (heuristic check failed: missing 'build/make' or 'build/soong' in 'repo list -p' output)." $EXIT_FAILURE
        return $EXIT_FAILURE
    fi
    # --- End Heuristic Check ---

    log_info "Confirmed Android Platform repository (based on heuristic): ${resolved_path}"
    return $EXIT_SUCCESS
}

function set_platform_repo() {
    local product="$1"
    local device_variant="$2" # e.g., "userdebug"
    local platform_root="$3"
    local lunch_target="${4:-}" # defaults to empty
    local resolved_root
    local envsetup_script

    # Validate arguments
    if [[ -z "$product" || -z "$device_variant" || -z "$platform_root" ]]; then
        log_error "Usage: set_platform_repo <product> <variant> <platform_root>" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    # Validate platform_root is a usable platform repo directory
    # This also resolves the path internally via is_repo_root_dir
    if ! is_platform_repo "$platform_root"; then
        # is_platform_repo already logs details
        log_error "Validation failed for platform root: '$platform_root'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    # Get the resolved absolute path (already validated)
    resolved_root=$(cd -- "$platform_root" && pwd -P)

    # Check for envsetup.sh existence robustly
    envsetup_script="${resolved_root}/build/envsetup.sh"
    if [[ ! -f "$envsetup_script" ]]; then
        log_error "Cannot find build/envsetup.sh in specified platform root: '${resolved_root}'" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ -z "$lunch_target" ]]; then
        if [[ -f "${resolved_root}/build/release/release_configs/trunk_staging.textproto" ]]; then
            lunch_target="${product}-trunk_staging-${device_variant}"
        else
            lunch_target="${product}-${device_variant}"
        fi
        log_info "Determined lunch target: ${BOLD}${lunch_target}${END}"
    fi

    local pushed=false
    if [[ "$PWD" != "$resolved_root" ]]; then
        # Temporarily change to the repo root to run the commands
        # Use pushd/popd to manage directory changes reliably
        log_info "Changing directory to '${resolved_root}' for setup..."

        pushd "$resolved_root" &> /dev/null || { log_error "Failed to pushd into platform root: '${resolved_root}'"; return $EXIT_FAILURE; }
        pushed=true

        log_info "Changed directory to '${resolved_root}' successfully."
    fi

    # Source the setup script. This executes it in the CURRENT shell.
    env_cmd=("." "${envsetup_script}")
    log_info "Sourcing Script: ${env_cmd[*]}..."
    run_command "${env_cmd[@]}"
    local source_status=$?
    if (( source_status != 0 )); then
        log_error "Sourcing ${envsetup_script} failed." "$source_status"
        if [[ "$pushed" == true ]]; then popd &> /dev/null; fi
        return "$source_status"
    fi

    log_info "Sourced envsetup.sh successfully."

    # Run the lunch command (should be defined after sourcing envsetup.sh).
    if ! check_command "lunch"; then
        log_error "'lunch' command not found after sourcing envsetup.sh. Setup failed." $EXIT_FAILURE
        if [[ "$pushed" == true ]]; then popd &> /dev/null; fi
        return $EXIT_FAILURE
    fi

    log_info "Running: ${BOLD}lunch ${lunch_target}${END}"

    local lunch_output
    local temp_file
    temp_file=$(mktemp)
    lunch "${lunch_target}" 1>"$temp_file" 2>&1
    lunch_output=$(cat "$temp_file")
    # Clean up the temporary file
    rm "$temp_file"

    # 'lunch' exits 0 and keeps the previous TARGET_PRODUCT when the target
    # cannot be resolved, so verify the outcome instead of the exit status.
    if [[ "$lunch_output" == *"error:"* || "${TARGET_PRODUCT:-}" != "${lunch_target%%-*}" ]]; then
        log_error "'lunch ${lunch_target}' failed. Output:$(printf '\n%s' "$lunch_output")" $EXIT_FAILURE
        if [[ "$pushed" == true ]]; then popd &> /dev/null; fi
        return $EXIT_FAILURE
    fi
    log_info "Build environment successfully set for ${lunch_target}."

    if [[ "$pushed" == true ]]; then
        popd &> /dev/null || log_warn "'popd' failed after successful setup. Current directory: $PWD"
        log_info "Setup complete. Returned to original directory via popd."
    fi
    return $EXIT_SUCCESS
}

# Function to create softlink
function create_soft_link() {
    if [[ $# -ne 2 ]]; then
        log_error "Usage: create_soft_link <file_name> <soft_link_target>"
        return $EXIT_FAILURE
    fi
    local file_name="$1"
    local soft_link_name="$2"
    local files=()

    # Enable nullglob so that patterns that don't match any files expand to nothing.
    shopt -s nullglob
    # Expand the pattern and populate the 'files' array.
    for f in ${file_name}; do
        files+=("$f")
    done
    # Disable nullglob
    shopt -u nullglob

    if [[ ${#files[@]} -eq 0 ]]; then
        log_error "create_soft_link: No files matched by pattern: '${file_name}'"
        return $EXIT_FAILURE
    fi

    for original_file in "${files[@]}"; do
        local current_soft_link_name
        if [[ "$soft_link_name" ==  *"*"* ]]; then
            local dir_path=$(dirname "$soft_link_name")
            local file_name=$(basename "${original_file}")
            current_soft_link_name="${dir_path}/${file_name}"
        else
            current_soft_link_name="$soft_link_name"
        fi
        if ! ln -s "${original_file}" "${current_soft_link_name}"; then
            local ln_exit_code=$?
            log_error "Failed to create soft link from '${original_file}' to '${current_soft_link_name}'. \
ln exited with code ${ln_exit_code}"
            return $EXIT_FAILURE # Exit the function on the first failure.
        fi
        log_info "Successfully created soft link '${current_soft_link_name}' -> '${original_file}'"
    done
    return $EXIT_SUCCESS
}

# Function to convert/normalize an 'ab://' string
function convert_ab_string() {
    local original_ab_string="$1"
    local __result_var="$2"  # The name of the variable to hold the output
    local ab_string_format="ab://<branch>/<build_target>/<build_id> or ab://<branch>/<build_target>/<build_id>/<file_name>"
    local ab_string_error_message="Invalid build string: '$original_ab_string'. Needs to be: $ab_string_format"

    if [[ "$original_ab_string" != ab://* ]]; then
        log_error "$ab_string_error_message"
        return $EXIT_FAILURE
    fi

    local path_string="${original_ab_string#ab://}"
    IFS='/' read -ra array <<< "$path_string"
    # The expected array length is 3 (branch/target/id) or 4 (branch/target/id/file)
    local array_len="${#array[@]}"
    if (( array_len < 3 || array_len > 4 )); then
        log_error "$ab_string_error_message"
        return $EXIT_FAILURE
    fi

    local branch="${array[0]}"
    local build_target="${array[1]}"
    local build_id=""
    local rest_string=""
    if (( array_len == 3 )); then
        build_id="${array[2]}"
        if [[ -z "$build_id" ]]; then
            build_id="latest"
        fi
    elif (( array_len == 4 )); then
        build_id="${array[2]}"
        rest_string="/${array[3]}"
    fi

    if [[ "$build_id" == "latest" || "$build_id" == "lkgb" ]]; then
        if [[ -f "$DEFAULT_BUILD_CHECKER" ]]; then
            local output
            local check_build_cmd="$DEFAULT_BUILD_CHECKER lkgb --branch $branch --target $build_target"
            output=$("$DEFAULT_BUILD_CHECKER" lkgb --branch "$branch" --target "$build_target")
            if [[ "$output" != *"$branch"* ]]; then
                log_error "Command $DEFAULT_BUILD_CHECKER lkgb --branch $branch --target $build_target \
returned: '$output'. Build target $branch/$build_target doesn't exist in go/ab"
                return $EXIT_FAILURE
            fi
            build_id=$(echo "$output" | awk '{print $3}')
        fi
    fi

    local final_string="ab://$branch/$build_target/$build_id$rest_string"
    if [[ "$original_ab_string" != "$final_string" ]]; then
        log_info "Input: $original_ab_string -> Converted: $final_string"
    fi
    printf -v "$__result_var" "%s" "$final_string"
    return $EXIT_SUCCESS
}

function parse_ab_url() {
    local url="$1"
    local branch_var="$2"
    local target_var="$3"
    local id_var="$4"

    if [[ "$url" != ab://* ]]; then
        log_error "Invalid ab URL format: $url" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    local path_part="${url#ab://}"
    local -a parts=()
    local IFS='/'
    read -r -a parts <<< "$path_part"

    if (( ${#parts[@]} < 2 )); then # Must have at least branch and target
        log_error "Malformed ab URL (not enough parts): $url" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ -z "${parts[0]}" ]]; then
        log_error "branch variable has no value, check url format: $url" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi

    if [[ -z "${parts[1]}" ]]; then
        log_error "target variable has no value, check url format: $url" $EXIT_FAILURE
        return $EXIT_FAILURE
    fi
    printf -v "$branch_var" "%s" "${parts[0]}"
    printf -v "$target_var" "%s" "${parts[1]}"

    if (( ${#parts[@]} >= 3 )) && [[ -n "${parts[2]}" ]]; then
        printf -v "$id_var" "%s" "${parts[2]}"
    else
        log_warn "id variable is empty, use 'latest' as default id"
        printf -v "$id_var" "%s" "latest"
    fi
    return $EXIT_SUCCESS
}

function query_latest_build_id() {
    local branch="$1"
    local build_target="$2"

    local file_path="${DOWNLOAD_PATH}/${branch}/${build_target}/latest"
    local build_info="${file_path}/BUILD_INFO"

    local fetch_cmd="fetch_artifact"
    if ! command -v fetch_artifact &> /dev/null; then
        if [[ -f "$DEFAULT_FETCH_ARTIFACT" ]]; then
            fetch_cmd="$DEFAULT_FETCH_ARTIFACT"
        else
            log_error "fetch_artifact binary not found. Cannot query latest build ID."
            return $EXIT_FAILURE
        fi
    fi

    mkdir -p "$file_path"
    if [[ -f "$build_info" ]]; then
        rm -f "$build_info"
    fi
    (
        cd "$file_path" || exit $EXIT_FAILURE
        "$fetch_cmd" --branch "$branch" --target "$build_target" --latest 'BUILD_INFO' > /dev/null 2>&1
    )
    local fetch_status=$?
    if (( fetch_status != 0 )) || [[ ! -f "$build_info" ]]; then
        log_error "Failed to fetch the latest BUILD_INFO from ab://${branch}/${build_target}/latest"
        return $EXIT_FAILURE
    fi

    local build_id
    build_id=$(sed -nE 's/.*"bid":[[:space:]]*"([^"]+).*/\1/p' "${build_info}" | head -n 1)
    if [[ -z "$build_id" ]]; then
        log_error "Failed to parse 'bid' from ${build_info}"
        return $EXIT_FAILURE
    fi

    printf "%s" "$build_id"
    return $EXIT_SUCCESS
}


function run_command() {
    local -a command_to_run=("$@")
    local status_code

    # log_info "Running: '${command_to_run[*]}'"

    "${command_to_run[@]}"
    status_code=$?
    if (( status_code == 0 )); then
        log_info "Succeeded."
    else
        log_error "Failed." "$status_code"
    fi

    return $status_code
}

# Stores the current time, in milliseconds since the epoch, in the variable
# named by $1. Starts no subshell when bash provides EPOCHREALTIME, so it can
# be called from a trap handler.
function current_time_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        # "1700000000.123456", or with a comma in some locales.
        local _ctm_now="${EPOCHREALTIME/[.,]/}"
        printf -v "$1" '%s' "${_ctm_now:0:${#_ctm_now}-3}"
    else
        printf -v "$1" '%s' "$(( $(date +%s) * 1000 ))"
    fi
}

# Reads /proc/<pid>/stat for process $1 and stores its state letter, process
# group and start time in the variables named by $2, $3 and $4. Fails when the
# process is gone.
function _rwt_proc_stat() {
    local IFS=$' \t\n'
    local _rwt_ps_text=""
    local -a _rwt_ps_field=()
    # The whole file, not one line: the process name is in it and may itself
    # contain a newline.
    { read -r -d '' _rwt_ps_text < "/proc/${1}/stat"; } 2> /dev/null || true
    # "pid (name) state ppid pgrp ...". The name may contain ") " too, so cut
    # at the last one.
    [[ "$_rwt_ps_text" == *") "* ]] || return 1
    read -r -a _rwt_ps_field <<< "${_rwt_ps_text##*) }"
    # Digits only: these values end up in arithmetic and in 'kill'.
    case "${_rwt_ps_field[2]:-x}${_rwt_ps_field[19]:-x}" in
        *[!0-9]*) return 1 ;;
    esac
    printf -v "$2" '%s' "${_rwt_ps_field[0]}"
    printf -v "$3" '%s' "${_rwt_ps_field[2]}"
    printf -v "$4" '%s' "${_rwt_ps_field[19]}"
}

# Lists process $1 and everything below it, as "pid:pgid:starttime " entries,
# in the variable named by $2. Reads /proc directly: nothing is forked, and the
# cost follows the size of this tree rather than the number of processes on
# the machine.
function _rwt_walk() {
    local IFS=$' \t\n'
    local -a _rwt_w_queue=("$1") _rwt_w_kids=()
    local -A _rwt_w_seen=()
    local _rwt_w_pid _rwt_w_state _rwt_w_pgid _rwt_w_start _rwt_w_line _rwt_w_file
    local _rwt_w_found="" _rwt_w_noglob=false _rwt_w_failglob=false
    # The inner loop needs pathname expansion, whatever the caller has set.
    if [[ "$-" == *f* ]]; then _rwt_w_noglob=true; set +f; fi
    if shopt -q failglob; then _rwt_w_failglob=true; shopt -u failglob; fi
    while (( ${#_rwt_w_queue[@]} > 0 )); do
        _rwt_w_pid="${_rwt_w_queue[0]}"
        _rwt_w_queue=("${_rwt_w_queue[@]:1}")
        [[ -z "${_rwt_w_seen[$_rwt_w_pid]:-}" ]] || continue
        _rwt_w_seen[$_rwt_w_pid]=1
        _rwt_proc_stat "$_rwt_w_pid" _rwt_w_state _rwt_w_pgid _rwt_w_start || continue
        _rwt_w_found+="${_rwt_w_pid}:${_rwt_w_pgid}:${_rwt_w_start} "
        # Every thread has a list of its own: a child is listed under the
        # thread that started it.
        for _rwt_w_file in /proc/"${_rwt_w_pid}"/task/*/children; do
            _rwt_w_line=""
            { read -r _rwt_w_line < "$_rwt_w_file"; } 2> /dev/null || true
            [[ -n "$_rwt_w_line" ]] || continue
            read -r -a _rwt_w_kids <<< "$_rwt_w_line"
            _rwt_w_queue+=("${_rwt_w_kids[@]}")
        done
    done
    if [[ "$_rwt_w_noglob" == "true" ]]; then set -f; fi
    if [[ "$_rwt_w_failglob" == "true" ]]; then shopt -s failglob; fi
    printf -v "$2" '%s' "$_rwt_w_found"
}

# Sends a signal (SIGKILL unless $1 names another) to every process below the
# calling shell, and not to the shell itself.
function kill_descendants() {
    local signal_name="${1:-KILL}" tree="" entry
    local -a entries=()
    _rwt_walk "$BASHPID" tree
    local IFS=$' \t\n'
    read -r -a entries <<< "$tree"
    for entry in "${entries[@]}"; do
        if [[ "${entry%%:*}" != "$BASHPID" ]]; then
            kill -s "$signal_name" "${entry%%:*}" 2> /dev/null || true
        fi
    done
}

# Sends each given signal to every process group in the tree below 'timeout'.
# Works on the variables of the run_with_timeout() call it serves.
function _rwt_signal_tree() {
    [[ -n "${_rwt_pid:-}" ]] || return 0
    local IFS=$' \t\n'
    local own="" ignored_a ignored_b entry pid pgid start state now_pgid now_start
    local signal_name fresh=""
    local -a entries=()
    local -A groups=()
    _rwt_proc_stat "$BASHPID" ignored_a own ignored_b || own=""

    # Once 'timeout' has been collected, its PID may belong to somebody else.
    [[ "$_rwt_reaped" == "true" ]] || _rwt_walk "$_rwt_pid" fresh
    # Whoever was seen earlier and is still there stays on the list: once its
    # parent has died, a process cannot be found by walking down from the top.
    read -r -a entries <<< "$_rwt_members"
    for entry in "${entries[@]}"; do
        [[ " ${fresh}" != *" ${entry} "* ]] || continue
        IFS=':' read -r pid pgid start <<< "$entry"
        _rwt_proc_stat "$pid" state now_pgid now_start || continue
        [[ "$now_pgid" == "$pgid" && "$now_start" == "$start" ]] || continue
        fresh+="${entry} "
    done
    _rwt_members="$fresh"

    # timeout's own group always, whatever the walk found: its members may
    # have lost their parent before we got here. Unlike the two uses of its
    # PID, this one is not held back once 'timeout' has been collected. A
    # process the command started after the last walk is on no list, and
    # only the group reaches it. The ID still means that group: the kernel
    # gives it to nobody else while one member of the group is alive.
    groups[$_rwt_pid]=1
    read -r -a entries <<< "$fresh"
    for entry in "${entries[@]}"; do
        IFS=':' read -r pid pgid start <<< "$entry"
        if (( pgid > 1 )); then groups[$pgid]=1; fi
    done
    # Never the process group of the shell that called run_with_timeout.
    [[ -z "$own" ]] || unset "groups[$own]"

    for signal_name in "$@"; do
        for pgid in "${!groups[@]}"; do
            kill -s "$signal_name" -- "-${pgid}" 2> /dev/null || true
        done
        # 'timeout' only moves into its own group a moment after it starts.
        [[ "$_rwt_reaped" == "true" ]] || kill -s "$signal_name" "$_rwt_pid" 2> /dev/null || true
    done
}

# Waits, for a moment at most, until 'timeout' has taken the place of the
# subshell that was started for it. Until then that process ignores SIGINT, as
# every command started with '&' does, and a SIGINT sent to it would be lost.
function _rwt_await_timeout() {
    [[ "$_rwt_started" != "true" && -n "${_rwt_pid:-}" ]] || return 0
    local state="" pgid="" start="" tries=0
    while (( tries < 2000 )); do
        _rwt_proc_stat "$_rwt_pid" state pgid start || break
        # 'timeout' makes itself the leader of a process group first thing.
        if [[ "$pgid" == "$_rwt_pid" || "$state" == "Z" ]]; then break; fi
        tries=$(( tries + 1 ))
    done
    _rwt_started=true
}

# Tells the caller's hook, if there is one, what is about to happen.
function _rwt_notify() {
    [[ -n "${RWT_SIGNAL_HOOK:-}" ]] || return 0
    declare -F "$RWT_SIGNAL_HOOK" > /dev/null || return 0
    "$RWT_SIGNAL_HOOK" "$@" || true
}

# Trap handler for SIGINT, SIGTERM, SIGHUP and SIGQUIT while a command runs.
function _rwt_on_signal() {
    local sig="$1" action="stop" now
    _rwt_woken=true
    current_time_ms now
    if [[ "$sig" == "QUIT" ]]; then
        # Never passed on: the command would dump core.
        action="kill"
    elif [[ -n "$_rwt_sig" ]]; then
        # One key press often arrives more than once: the signal reaches a
        # nested script directly and again through its own 'timeout', and a
        # closing terminal and the shell both send SIGHUP. Only a repeat that
        # comes clearly later means "stop waiting".
        if [[ "$sig" == "HUP" ]]; then return 0; fi
        if (( now >= _rwt_first_ms && now - _rwt_first_ms < RWT_REPEAT_MS )); then return 0; fi
        action="kill"
    else
        _rwt_first_ms="$now"
    fi
    _rwt_notify "$sig" "$action"
    [[ "$_rwt_sig" == "QUIT" ]] || _rwt_sig="$sig"
    if [[ -z "$_rwt_pid" ]]; then
        # The command has not been started, or its PID is not known yet.
        [[ "$_rwt_pending" == "kill" ]] || _rwt_pending="$action"
        return 0
    fi
    if [[ "$action" == "kill" ]]; then
        _rwt_signal_tree KILL
    else
        _rwt_await_timeout
        _rwt_signal_tree "$sig" CONT
    fi
}

# Trap handler for SIGTSTP (Ctrl+Z) while a command runs.
function _rwt_on_stop() {
    _rwt_woken=true
    _rwt_signal_tree STOP
    _rwt_notify TSTP suspend
    trap - TSTP
    kill -s TSTP "$BASHPID"     # execution stops here until 'fg' or a signal
    trap '_rwt_on_stop' TSTP
    _rwt_signal_tree CONT
    # A signal that woke us up is reported in its own right.
    [[ -n "$_rwt_sig" ]] || _rwt_notify TSTP resume
}

# Runs a command under a hard wall-clock timeout.
#
# Arguments:
#   $1 - Timeout duration, a GNU 'timeout' DURATION string (e.g. '15s', '30m').
#   $@ - The command and its arguments.
#
# Returns:
#   The command's own exit code, or $EXIT_TIMEOUT if it had to be killed at the
#   deadline. After a signal (see below): 130 for SIGINT, 143 for SIGTERM, 129
#   for SIGHUP, 131 for SIGQUIT. Only a caller that survives the signal sees
#   those.
#
# Signals that arrive while the command runs:
#   * SIGINT, SIGTERM, SIGHUP: passed on to every process the command started,
#     also to those that moved to a process group or session of their own.
#     'timeout' kills its own group TIMEOUT_KILL_GRACE later. A second SIGINT
#     or SIGTERM kills everything at once.
#   * SIGQUIT (Ctrl+\): everything is killed at once, with SIGKILL, so nothing
#     dumps core.
#   * SIGTSTP (Ctrl+Z): everything is frozen and the calling shell stops like
#     any job. 'fg' continues both.
#   * When the command has ended, whatever it left behind is killed, the
#     caller's traps are put back, and the signal is raised again in the
#     calling shell. The caller's own trap runs then, or the default action
#     ends the script, exactly as for any other command.
#   * A signal the caller ignores stays ignored, here and in the command.
#   * RWT_SIGNAL_HOOK and RWT_REPEAT_MS, near the top of this file, adjust it.
#
# Notes:
#   * stdout/stderr are passed straight through, so this works both bare
#     (streaming) and inside $(...) (capturing).
#   * On success this function emits NO log output of its own, so capturing
#     callers never get log noise mixed into the captured value.
#   * '--foreground' is intentionally NOT used. Without it, 'timeout' places the
#     child in its own process group and signals the entire group, so
#     grandchildren (fetch_artifact, fastboot, ...) are cleaned up too. With
#     '--foreground' they survive and keep holding the device.
#   * That process group is not the terminal's foreground one, so the terminal
#     sends it none of Ctrl+C, Ctrl+\ and Ctrl+Z. They only reach the calling
#     shell, and bash runs a trap only when the command it waits for has
#     ended. So the command runs in the background and is waited for with
#     'wait', which a trap does interrupt.
#   * A command started with '&' begins with SIGINT and SIGQUIT ignored, and
#     could then not be stopped by either. Both are put back to the default
#     before 'timeout' is started, so that the command starts with the same
#     signals as one started in the foreground. Do not simplify this to
#     'timeout ... &'.
#   * stdin comes from /dev/null. A child that touches the terminal from a
#     background group is stopped by the kernel and never wakes up: reading
#     raises SIGTTIN, and calling tcsetattr raises SIGTTOU. 'ssh -t' does call
#     tcsetattr, which is how acloud used to freeze while booting a Cuttlefish
#     device. With no terminal on stdin, 'ssh -t' skips that step. Anything run
#     under a timeout is non interactive anyway.
#   * Do not put a long call inside a pipeline or $(...) if the caller's own
#     trap has to act quickly: the signal is then handled in that subshell,
#     and the caller's trap waits for the whole pipeline.
#   * Uses '$!'. A caller that relies on '$!' must read it before calling.
#   * Returns non-zero on timeout, so under 'set -e' callers MUST invoke this in
#     a condition or append '|| rc=$?'.
function run_with_timeout() {
    local duration="$1"
    shift

    if [[ -z "$duration" ]] || (( $# == 0 )); then
        log_error "Usage: run_with_timeout <duration> <command> [args...]"
        return $EXIT_FAILURE
    fi

    # In a subshell, 'trap -p' still lists the parent's traps although they no
    # longer apply there. Setting any trap first makes it truthful. A subshell
    # has no RETURN trap, so this one changes nothing.
    [[ "$BASHPID" == "$$" ]] || trap - RETURN
    local _rwt_pid="" _rwt_sig="" _rwt_pending="" _rwt_woken=false
    local _rwt_members="" _rwt_reaped=false _rwt_started=false _rwt_first_ms=0
    local _rwt_name _rwt_text _rwt_mark="rwt-${BASHPID}-${RANDOM}${RANDOM}-end"
    local -A _rwt_saved=()
    local -a _rwt_taken=() _rwt_unignore=()
    # What 'trap -p' prints for each signal: nothing for one that is not
    # trapped. One subshell for all five. The marker lines keep them apart,
    # because a trap command may itself span several lines.
    _rwt_text=$(
        for _rwt_name in INT TERM HUP QUIT TSTP; do
            trap -p "$_rwt_name"
            printf '%s\n' "$_rwt_mark"
        done
    )$'\n'
    for _rwt_name in INT TERM HUP QUIT TSTP; do
        _rwt_saved[$_rwt_name]="${_rwt_text%%"${_rwt_mark}"$'\n'*}"
        _rwt_saved[$_rwt_name]="${_rwt_saved[$_rwt_name]%$'\n'}"
        _rwt_text="${_rwt_text#*"${_rwt_mark}"$'\n'}"
        # A signal the caller ignores stays ignored, here and in the command.
        if [[ "${_rwt_saved[$_rwt_name]}" == "trap -- '' SIG${_rwt_name}" ]]; then
            continue
        fi
        _rwt_taken+=("$_rwt_name")
        if [[ "$_rwt_name" == "TSTP" ]]; then
            trap '_rwt_on_stop' TSTP
        else
            trap "_rwt_on_signal ${_rwt_name}" "$_rwt_name"
        fi
        if [[ "$_rwt_name" == "INT" || "$_rwt_name" == "QUIT" ]]; then
            _rwt_unignore+=("$_rwt_name")
        fi
    done

    local status_code=0
    # A signal may have arrived already. Then the command is not started.
    if [[ -z "$_rwt_sig" ]]; then
        (
            (( ${#_rwt_unignore[@]} == 0 )) || trap - "${_rwt_unignore[@]}"
            exec timeout -k "$TIMEOUT_KILL_GRACE" "$duration" "$@"
        ) < /dev/null &
        _rwt_pid=$!
        # A signal that arrived before the PID was known.
        if [[ "$_rwt_pending" == "kill" ]]; then
            _rwt_signal_tree KILL
        elif [[ -n "$_rwt_pending" ]]; then
            _rwt_await_timeout
            _rwt_signal_tree "$_rwt_sig" CONT
        fi
        _rwt_pending=""

        while true; do
            _rwt_woken=false
            status_code=0
            wait "$_rwt_pid" 2> /dev/null || status_code=$?
            # 'wait' also returns when one of our traps ran. Asking again is
            # safe: bash gives the same exit status each time.
            if [[ "$_rwt_woken" == "true" ]]; then continue; fi
            if (( status_code > 128 )) && kill -0 "$_rwt_pid" 2> /dev/null; then continue; fi
            break
        done
        _rwt_reaped=true
        # After a signal, nothing the command started may outlive it.
        if [[ -n "$_rwt_sig" ]]; then _rwt_signal_tree KILL; fi
        _rwt_pid=""
    fi

    # The caller's traps go back one signal at a time, each in a single step.
    # Dropping ours first and restoring afterwards would leave a moment in
    # which a signal the caller traps met the default action.
    for _rwt_name in ${_rwt_taken[@]+"${_rwt_taken[@]}"}; do
        if [[ -n "${_rwt_saved[$_rwt_name]}" ]]; then
            eval "${_rwt_saved[$_rwt_name]}"
        else
            trap - "$_rwt_name"
        fi
    done

    if [[ -n "$_rwt_sig" ]]; then
        if [[ "$_rwt_sig" == "QUIT" ]]; then
            # Raise it again only for a caller that traps it. A bash that does
            # not trap SIGQUIT ignores it, so nobody else would notice.
            [[ -z "${_rwt_saved[QUIT]}" ]] || kill -s QUIT "$BASHPID"
            return 131
        fi
        # Hand the signal back: the caller's trap runs, or the default action
        # ends the script. BASHPID rather than $$, so that inside $( ) only
        # the subshell is affected.
        kill -s "$_rwt_sig" "$BASHPID"
        case "$_rwt_sig" in
            INT) return 130 ;;
            HUP) return 129 ;;
            *)   return 143 ;;
        esac
    fi

    # 124: terminated by SIGTERM at the deadline.
    # 137: 128+9, the --kill-after SIGKILL had to be used.
    if (( status_code == 124 || status_code == 137 )); then
        log_warn "Timed out after ${duration}: $*"
        return $EXIT_TIMEOUT
    fi

    return $status_code
}

# Converts a GNU 'timeout' style DURATION string into whole seconds.
#
# Arguments:
#   $1 - Duration string: a non-negative integer with an optional s/m/h/d
#        suffix, e.g. '30', '45s', '3m', '2h', '1d'.
#
# Returns:
#   $EXIT_SUCCESS and writes the number of seconds to stdout, or $EXIT_FAILURE
#   for anything it cannot parse.
#
# Notes:
#   * Fractional durations such as '1.5m' are rejected on purpose. Everything in
#     this tree uses whole units, and accepting floats would mean callers could
#     not do integer arithmetic on the result.
function duration_to_seconds() {
    local spec="$1"

    if [[ ! "$spec" =~ ^([0-9]+)([smhd]?)$ ]]; then
        log_error "Invalid duration '$spec'. Expected e.g. '30', '45s', '3m', '2h'."
        return $EXIT_FAILURE
    fi

    # Force base 10: a zero-padded value like '08' would otherwise be read as an
    # invalid octal literal and abort the arithmetic.
    local value=$(( 10#${BASH_REMATCH[1]} ))

    case "${BASH_REMATCH[2]}" in
        ""|s) printf '%s' "$value" ;;
        m)    printf '%s' "$(( value * 60 ))" ;;
        h)    printf '%s' "$(( value * 3600 ))" ;;
        d)    printf '%s' "$(( value * 86400 ))" ;;
    esac
    return $EXIT_SUCCESS
}

# Polls a command until it succeeds or the budget runs out.
#
# This is the counterpart to run_with_timeout(): that one bounds a single slow
# command, this one retries a fast command that is expected to fail for a while
# and then recover (a device rebooting, a bridge reconnecting, a service warming
# up).
#
# Arguments:
#   $1 - Total budget, a DURATION string. '0' means "try exactly once and do not
#        wait", which keeps this usable at call sites that must not block.
#   $2 - Delay between attempts, a DURATION string.
#   $3 - Human readable description of what is being waited for, used in logs.
#   $@ - The command and its arguments.
#
# Returns:
#   $EXIT_SUCCESS as soon as the command succeeds, $EXIT_TIMEOUT if the budget
#   ran out, or $EXIT_FAILURE if the arguments were invalid.
#
# Notes:
#   * The command runs in the CURRENT shell, not a subshell, so a shell function
#     passed here can still set global variables. Do not "tidy" this into
#     $(...) or a pipeline.
#   * The command is always attempted at least once, even with a budget of 0.
#   * No sleep happens after the final attempt, so this returns as soon as the
#     budget is spent rather than one interval later.
#   * Returns non-zero on timeout, so under 'set -e' callers MUST invoke this in
#     a condition or append '|| rc=$?'.
function wait_for_condition() {
    local timeout_spec="$1"
    local interval_spec="$2"
    local description="$3"
    shift 3

    if [[ -z "$timeout_spec" || -z "$interval_spec" || -z "$description" ]] \
            || (( $# == 0 )); then
        log_error "Usage: wait_for_condition <timeout> <interval> <description> \
<command> [args...]"
        return $EXIT_FAILURE
    fi

    local timeout_sec interval_sec
    timeout_sec=$(duration_to_seconds "$timeout_spec") || return $EXIT_FAILURE
    interval_sec=$(duration_to_seconds "$interval_spec") || return $EXIT_FAILURE

    if (( interval_sec <= 0 )); then
        log_error "wait_for_condition interval must be greater than zero."
        return $EXIT_FAILURE
    fi

    local deadline=$(( $(date +%s) + timeout_sec ))
    local attempt=0

    while true; do
        # Plain assignment, not '(( attempt++ ))'. An arithmetic command whose
        # expression evaluates to zero returns exit status 1, and a
        # post-increment from 0 does exactly that, which would abort the first
        # iteration for anyone running under 'set -e'.
        attempt=$(( attempt + 1 ))

        if "$@"; then
            if (( attempt > 1 )); then
                log_info "Success after ${attempt} attempts: ${description}"
            fi
            return $EXIT_SUCCESS
        fi

        local now
        now=$(date +%s)
        # Stop if the next attempt would land past the deadline. Sleeping first
        # and checking afterwards would overshoot the budget every time.
        if (( now + interval_sec > deadline )); then
            break
        fi

        log_info "Still waiting for ${description}. Retrying in ${interval_sec}s \
($(( deadline - now ))s left)."
        sleep "$interval_sec"
    done

    # A budget of 0 is an explicit "just check once", so do not dress the result
    # up as a timeout in the logs.
    if (( timeout_sec > 0 )); then
        log_error "Gave up after ${timeout_spec} waiting for ${description}."
    fi
    return $EXIT_TIMEOUT
}

function common_lib::validate_manifest_build_type() {
    local build_type="$1"
    local manifest_file="$2"

    if [[ ! -f "$manifest_file" ]]; then
        log_error "Manifest file not found: $manifest_file"
        return $EXIT_FAILURE
    fi

    local manifest_content
    manifest_content=$(<"$manifest_file")

    if [[ "$build_type" == "pb" || "$build_type" == "sb" ]]; then
        if [[ "$manifest_content" != *"platform/system/core"* && "$manifest_content" != *"gs-pixel"* ]]; then
            log_error "Manifest does not appear to be a Platform/GSI manifest (missing platform/system/core or gs-pixel)."
            return $EXIT_FAILURE
        fi
    elif [[ "$build_type" == "kb" ]]; then
        if [[ "$manifest_content" != *"kernel/common"* ]]; then
            log_error "Manifest does not appear to be a Kernel manifest (missing kernel/common)."
            return $EXIT_FAILURE
        fi
    elif [[ "$build_type" == "vkb" ]]; then
        if [[ "$manifest_content" != *"private/google-modules/soc"* ]]; then
            log_error "Manifest does not appear to be a Vendor Kernel manifest (missing private/google-modules/soc)."
            return $EXIT_FAILURE
        fi
    else
        log_warn "Unknown build_type '$build_type'. Skipping strict manifest validation."
    fi

    return $EXIT_SUCCESS
}

function common_lib::fetch_manifest() {
    local __fm_build_type="$1"
    local __fm_ab_url="$2"
    local __fm_out_ref="$3"

    local __fm_ab_pattern="^ab://([^/]+)/([^/]+)/([0-9]+)$"
    if [[ ! "$__fm_ab_url" =~ $__fm_ab_pattern ]]; then
        log_error "Invalid --sync-manifest URL format: $__fm_ab_url. Expected: ab://<branch>/<target>/<build_id>"
        return $EXIT_FAILURE
    fi

    local __fm_branch="${BASH_REMATCH[1]}"
    local __fm_target="${BASH_REMATCH[2]}"
    local __fm_build_id="${BASH_REMATCH[3]}"
    local __fm_manifest_filename="manifest_${__fm_build_id}.xml"

    local __fm_download_dir="$DOWNLOAD_PATH/$__fm_branch/$__fm_target/$__fm_build_id"
    if [[ ! -d "$__fm_download_dir" ]]; then
        mkdir -p "$__fm_download_dir"
    fi

    local __fm_cache_file="$__fm_download_dir/$__fm_manifest_filename"

    if [[ ! -f "$__fm_cache_file" ]]; then
        log_info "Fetching $__fm_manifest_filename from ab://${__fm_branch}/${__fm_target}/${__fm_build_id}..."
        pushd "$__fm_download_dir" > /dev/null || return $EXIT_FAILURE
        "$DEFAULT_FETCH_ARTIFACT" --branch "${__fm_branch}" --target "${__fm_target}" --bid "${__fm_build_id}" "${__fm_manifest_filename}"
        local __fm_fetch_exit_code=$?
        popd > /dev/null || return $EXIT_FAILURE

        if (( __fm_fetch_exit_code != 0 )); then
            log_error "Failed to fetch manifest for $__fm_ab_url"
            return $EXIT_FAILURE
        fi
    else
        log_info "Using cached manifest $__fm_cache_file"
    fi

    if [[ ! -f "$__fm_cache_file" ]]; then
        log_error "Manifest not found at expected path: $__fm_cache_file"
        return $EXIT_FAILURE
    fi

    if ! common_lib::validate_manifest_build_type "$__fm_build_type" "$__fm_cache_file"; then
        log_error "Manifest validation failed for $__fm_ab_url"
        return $EXIT_FAILURE
    fi

    if [[ -n "$__fm_out_ref" ]]; then
        printf -v "$__fm_out_ref" "%s" "$__fm_cache_file"
    fi

    return $EXIT_SUCCESS
}

function set_env_var() {
    local var_name="$1"
    local var_value="$2"

    # Validate variable name (POSIX-compliant)
    if ! [[ "$var_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        log_error "Invalid environment variable name '$var_name'"
        return $EXIT_FAILURE
    fi

    export "$var_name=$var_value"
    log_info "Exported environment variable: ${var_name}='${var_value}'"
    return $EXIT_SUCCESS
}
function common_lib::enter_interactive_fix_mode() {
    local prompt_message="$1"
    local non_interactive_flag="${2:-false}"

    if [[ "$non_interactive_flag" == "true" ]]; then
        log_error "${prompt_message} Failed in non-interactive mode."
        # Return 5, which maps to "bad"
        return 5
    fi

    local rv=5 # Default to 'bad'
    cat <<-EOF2 1>&2
    ${YELLOW}${prompt_message}${END}
    Spawning a new shell.
    You can attempt to fix the issue (e.g., resolve merge conflicts).
    Once done, exit this shell with one of the following codes:
      ${GREEN}exit 0${END}:     Retry the operation. If successful, bisection continues.
      ${ORANGE}exit 125${END}:   '${BOLD}Skip${END}${YELLOW}' this commit (mark as untestable).
      ${RED}exit 1-124${END}:   Mark this commit as '${BOLD}bad${END}${YELLOW}' (e.g., exit 1 or exit 5).
      ${RED}exit 128-255${END}:  '${BOLD}Abort${END}${YELLOW}' the entire bisection process immediately.
EOF2
    bash -i
    rv=$?
    return "${rv}"
}

function common_lib::get_active_manifest_name() {
    local tree_path="${1:-.}"
    local manifest_file="$tree_path/.repo/manifest.xml"
    local manifest_name="default.xml"

    if [[ -L "$manifest_file" ]]; then
        manifest_name=$(basename "$(readlink "$manifest_file")")
    elif [[ -f "$manifest_file" ]]; then
        local included_name
        included_name=$(sed -nE 's/.*<include name="([^"]*)".*/\1/p' "$manifest_file" | head -n 1)
        if [[ -n "$included_name" ]]; then
            manifest_name="$included_name"
        else
            log_warn "Regular manifest file '$manifest_file' has no <include>."
            log_warn "Defaulting to '$manifest_name', which may overwrite a custom manifest during restore."
        fi
    fi
    echo "$manifest_name"
}

function common_lib::sync_tree_to_manifest() {
    local tree_path="$1"
    local manifest_filename="$2"
    local type_code="${3:-repo}"

    log_info "[$type_code] Syncing tree '$tree_path' to $manifest_filename..."
    pushd "$tree_path" > /dev/null || {
        log_error "[$type_code] Failed to cd into $tree_path"
        return $EXIT_FAILURE
    }

    repo init -m "$manifest_filename" || {
        log_error "[$type_code] repo init failed for $manifest_filename"
        popd > /dev/null
        return $EXIT_FAILURE
    }

    repo sync -c -j"$(nproc)" || {
        log_error "[$type_code] repo sync failed for $manifest_filename"
        popd > /dev/null
        return $EXIT_FAILURE
    }

    popd > /dev/null
    return $EXIT_SUCCESS
}

function common_lib::parse_artifact_url() {
    local build_str="$1"
    local -n branch_ref="$2"
    local -n target_ref="$3"
    local -n ids_ref="$4"
    local -n type_ref="$5" # Will be 'range', 'list', 'single', 'local', or 'none'
    local -n filename_ref="$6"

    # Support for "none" to skip flashing specific build artifacts
    if [[ "${build_str,,}" == "none" ]]; then
        type_ref="none"
        ids_ref=("none")
        branch_ref="none"
        target_ref="none"
        return $EXIT_SUCCESS
    fi

    if [[ "$build_str" != ab://* ]]; then
        if [[ -d "$build_str" ]]; then
            type_ref="local"
            ids_ref=("$build_str")
            return $EXIT_SUCCESS
        else
            log_error "Build string is not a valid 'ab://' URL or a local directory: $build_str"
            return $EXIT_FAILURE
        fi
    fi

    local path_part="${build_str#ab://}"
    local -a parts=()
    local IFS='/'
    read -r -a parts <<< "$path_part"

    if (( ${#parts[@]} < 3 )); then
        log_error "Malformed ab URL. Expected at least 3 parts: ab://<branch>/<target>/<ids>[/<filename>]. Got: ${build_str}"
        return $EXIT_FAILURE
    fi

    if [[ -z "${parts[0]}" || -z "${parts[1]}" || -z "${parts[2]}" ]]; then
        log_error "The branch, target, or ids cannot be empty string. Got: ${build_str}"
        return $EXIT_FAILURE
    fi

    branch_ref="${parts[0]}"
    target_ref="${parts[1]}"
    local id_part
    id_part=$(echo "${parts[2]}" | tr -d '[:space:]')

    if (( ${#parts[@]} >= 4 )); then
        filename_ref="${parts[3]}"
    fi

    if [[ "$id_part" == *","* ]]; then
        type_ref="list"
        local old_ifs=$IFS; IFS=','
        read -r -a ids_ref <<< "$id_part"
        IFS=$old_ifs
        for id in "${ids_ref[@]}"; do
            if ! [[ "$id" =~ ^[0-9]+$ ]]; then
                log_error "Invalid build ID in list. All IDs must be numeric: $id"
                return $EXIT_FAILURE
            fi
        done
        mapfile -t sorted_ids < <(printf "%s\n" "${ids_ref[@]}" | sort -n)
        ids_ref=("${sorted_ids[@]}")
    elif [[ "$id_part" == *"-"* ]]; then
        type_ref="range"
        local id1 id2
        id1=$(echo "$id_part" | cut -d'-' -f1)
        id2=$(echo "$id_part" | cut -d'-' -f2)
        if ! [[ "$id1" =~ ^[0-9]+$ && "$id2" =~ ^[0-9]+$ ]]; then
            log_error "Invalid range format. IDs must be numeric: $id_part"
            return $EXIT_FAILURE
        fi
        if (( id1 >= id2 )); then
            log_error "Invalid range: start ID ($id1) must be less than end ID ($id2)."
            return $EXIT_FAILURE
        fi
        ids_ref=("$id1" "$id2")
    else
        type_ref="single"
        # A single ID can be numeric or "latest"
        if ! [[ "$id_part" =~ ^[0-9]+$ || "$id_part" == "latest" ]]; then
            log_error "Invalid build ID. Must be numeric or 'latest': $id_part"
            return $EXIT_FAILURE
        fi
        ids_ref=("$id_part")
    fi
    return $EXIT_SUCCESS
}

function common_lib::parse_change_string() {
    local build_str="$1"
    local -n tree_path_ref="$2"
    local -n project_ref="$3"
    local -n ids_ref="$4"
    local -n type_ref="$5" # 'range', 'list', 'local', 'ab', 'fixed_commit', 'none', 'manifest_diff'

    # Support for "none" to skip flashing specific build artifacts
    if [[ "${build_str,,}" == "none" ]]; then
        type_ref="none"
        ids_ref=("none")
        tree_path_ref="none"
        project_ref="none"
        return $EXIT_SUCCESS
    fi

    # Check for standalone ab:// URL first
    if [[ "$build_str" == ab://* ]]; then
        local branch target ab_type filename
        local -a ab_ids=()
        if ! common_lib::parse_artifact_url "$build_str" branch target ab_ids ab_type filename; then
            return $EXIT_FAILURE
        fi
        type_ref="ab" # Keep it as 'ab' for the caller, but now it's validated!
        return $EXIT_SUCCESS
    fi

    # Separate path and revision parts
    local path_part
    local revision_part=""
    if [[ "$build_str" == *:* ]]; then
        path_part="${build_str%%:*}"
        revision_part="${build_str#*:}"
    else
        path_part="$build_str"
    fi

    # Improved logic to find the true Android tree root by searching for .repo
    local expanded_path="${path_part/#\~/$HOME}"
    local abs_path
    abs_path=$(realpath -m "$expanded_path" 2>/dev/null || echo "$expanded_path")

    local found_tree=""
    if found_tree=$(find_repo_root "$abs_path" 2>/dev/null); then
        tree_path_ref="$found_tree"
        if [[ "$abs_path" == "$found_tree" ]]; then
            project_ref=""
        else
            project_ref="${abs_path#$found_tree/}"
        fi
    else
        if [[ -z "$revision_part" ]]; then
            # When there's no revision part, assume the path is the tree root.
            # This elegantly supports --sync-manifest on empty directories.
            tree_path_ref="$abs_path"
            project_ref=""
        else
            tree_path_ref="UNRESOLVED_TREE_PATH"
            project_ref="UNRESOLVED_PROJECT"
        fi
    fi

    # Check for local path without project/revision part
    if [[ -z "$revision_part" ]]; then
        type_ref="local"
        return $EXIT_SUCCESS
    fi

    if [[ "$revision_part" == ab://* ]]; then
        local branch target ab_type filename
        local -a ab_ids=()
        if ! common_lib::parse_artifact_url "$revision_part" branch target ab_ids ab_type filename; then
            log_error "Failed to parse ab:// URL in manifest diff: $revision_part"
            return $EXIT_FAILURE
        fi
        if [[ "$ab_type" != "range" ]]; then
            log_error "manifest_diff requires a range of Build IDs (e.g., ab://branch/target/123-456). Got: $revision_part"
            return $EXIT_FAILURE
        fi
        type_ref="manifest_diff"
        ids_ref=("$branch" "$target" "${ab_ids[0]}" "${ab_ids[1]}")
    elif [[ "$revision_part" == *","* ]]; then
        type_ref="list"
        local old_ifs=$IFS; IFS=','
        read -r -a ids_ref <<< "$revision_part"
        IFS=$old_ifs
        for c in "${ids_ref[@]}"; do
            if [[ ! "$c" =~ ^[a-fA-F0-9]+$ ]]; then
                log_error "Invalid git commit hash format in list: $c"
                return $EXIT_FAILURE
            fi
        done
    elif [[ "$revision_part" == *"-"* ]]; then
        type_ref="range"
        local c1 c2
        c1=$(echo "$revision_part" | cut -d'-' -f1)
        c2=$(echo "$revision_part" | cut -d'-' -f2)
        if [[ ! "$c1" =~ ^[a-fA-F0-9]+$ || ! "$c2" =~ ^[a-fA-F0-9]+$ ]]; then
            log_error "Invalid git commit hash format in range: $revision_part"
            return $EXIT_FAILURE
        fi
        ids_ref=("$c1" "$c2")
    elif [[ -n "$revision_part" ]]; then
        type_ref="fixed_commit"
        if [[ ! "$revision_part" =~ ^[a-fA-F0-9]+$ ]]; then
            log_error "Invalid git commit hash format: $revision_part"
            return $EXIT_FAILURE
        fi
        ids_ref=("$revision_part")
    else
        log_error "Invalid revision format. Revision part is empty for: $build_str"
        return $EXIT_FAILURE
    fi
    return $EXIT_SUCCESS
}

function common_lib::check_disk_space() {
    local min_required_gb="$1"
    shift
    local -a dirs_to_check=("$@")
    local min_required_kb=$(( min_required_gb * 1024 * 1024 ))

    # Check if DOWNLOAD_PATH is defined and different from /tmp
    if [[ -n "${DOWNLOAD_PATH:-}" && "${DOWNLOAD_PATH}" != "/tmp"* ]]; then
        dirs_to_check+=("$DOWNLOAD_PATH")
    fi

    for dir in "${dirs_to_check[@]}"; do
        if [[ ! -d "$dir" ]]; then
            continue
        fi

        local free_space_kb
        free_space_kb=$(df -k "$dir" | awk 'NR==2 {print $4}')

        if (( free_space_kb < min_required_kb )); then
            local free_space_gb=$(( free_space_kb / 1024 / 1024 ))
            local error_msg="Insufficient disk space on partition hosting '$dir'. Found ${free_space_gb}GB, required ${min_required_gb}GB."

            # Add specific hint for /tmp
            if [[ "$dir" == "/tmp" || "$dir" == "/tmp/"* ]]; then
                error_msg+=$'\n[HINT] Downloaded test suites (e.g. android-cts.zip) can be huge. '
                error_msg+="If /tmp is a tmpfs (RAM disk), you can expand it by running:"$'\n'
                error_msg+="    sudo mount -o remount,size=${min_required_gb}G /tmp"$'\n'
                error_msg+="Alternatively, modify DOWNLOAD_PATH in common_lib.sh to point to a physical disk."
            fi

            log_error "$error_msg"
            return $EXIT_FAILURE
        else
            log_info "Disk space check passed for '$dir' ($(( free_space_kb / 1024 / 1024 ))GB free)."
        fi
    done

    return $EXIT_SUCCESS
}

function common_lib::diff_manifests() {
    local good_manifest="$1"
    local bad_manifest="$2"
    local -n changed_projects_ref="$3"
    local build_type="${4:-}"
    shift 4 || true
    # Remaining arguments are ignore projects

    if [[ ! -f "$good_manifest" || ! -f "$bad_manifest" ]]; then
        log_error "diff_manifests: Missing manifest file(s)."
        return $EXIT_FAILURE
    fi

    local script_dir
    script_dir="$(dirname "${BASH_SOURCE[0]}")"
    local python_tool="${script_dir}/lib/diff_manifests.py"

    if [[ ! -f "$python_tool" ]]; then
        log_error "diff_manifests: Python tool not found at $python_tool"
        return $EXIT_FAILURE
    fi

    local -a py_args=("$good_manifest" "$bad_manifest" "--format" "parsable")
    if [[ -n "$build_type" ]]; then
        py_args+=("--build_type" "$build_type")
    fi
    for ig in "$@"; do
        py_args+=("--ignore" "$ig")
    done

    local output
    output=$("$python_tool" "${py_args[@]}" 2>/dev/null)
    local status=$?
    if (( status != 0 )); then
        log_error "Failed to diff manifests. Python script error."
        return $EXIT_FAILURE
    fi

    changed_projects_ref=()
    if [[ -n "$output" ]]; then
        while IFS= read -r line; do
            changed_projects_ref+=("$line")
        done <<< "$output"
    fi

    return $EXIT_SUCCESS
}
