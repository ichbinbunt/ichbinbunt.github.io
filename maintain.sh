#!/usr/bin/env bash
set -Eeuo pipefail

# Configuration
REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "Error: Run this script inside your Git repository."
    exit 1
}

BRANCH="main"
REMOTE="origin"
POLL_INTERVAL=1

# Claude instruction header
read -r -d '' HEADER <<'CLAUDE_HEADER' || true
You maintain a single-page HTML website in the file index.html. There is one folder `images` with all necessary images. I will list the images with their dimensions and the current index.html below. Your output must be a git diff that I can apply with `git apply`. Here is your task:
CLAUDE_HEADER

# Clipboard support: choose based on active display server

if [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]] &&
   command -v wl-paste >/dev/null &&
   command -v wl-copy >/dev/null; then

    clipboard_read() {
        wl-paste --no-newline 2>/dev/null || true
    }

    clipboard_write() {
        wl-copy
    }

elif [[ -n "${DISPLAY:-}" ]] && command -v xclip >/dev/null; then

    clipboard_read() {
        xclip -selection clipboard -o 2>/dev/null || true
    }

    clipboard_write() {
        xclip -selection clipboard -i
    }

else
    echo "Error: No supported graphical clipboard detected."
    exit 1
fi

# Brave browser detection and launcher

detect_brave() {

    if command -v brave-browser >/dev/null 2>&1; then
        BRAVE_TYPE="native"
        BRAVE_CMD="$(command -v brave-browser)"

    elif command -v brave >/dev/null 2>&1; then
        BRAVE_TYPE="native"
        BRAVE_CMD="$(command -v brave)"

    elif command -v flatpak >/dev/null 2>&1 &&
         flatpak info com.brave.Browser >/dev/null 2>&1; then
        BRAVE_TYPE="flatpak"
        BRAVE_CMD="flatpak"

    elif command -v snap >/dev/null 2>&1 &&
         snap list brave >/dev/null 2>&1; then
        BRAVE_TYPE="snap"
        BRAVE_CMD="brave"

    else
        echo "Error: No Brave browser installation found."
        exit 1
    fi

    echo "Detected Brave installation: $BRAVE_TYPE"
}

brave_open() {

    case "$BRAVE_TYPE" in

        native)
            "$BRAVE_CMD" "$@" >/dev/null 2>&1 &
            ;;

        flatpak)
            flatpak run com.brave.Browser "$@" \
                >/dev/null 2>&1 &
            ;;

        snap)
            brave "$@" >/dev/null 2>&1 &
            ;;

    esac
}

detect_brave

TMP="$(mktemp -d -t website-edit-XXXXXX)"
OLD="$TMP/old"
NEW="$TMP/new"
PROMPT="$TMP/prompt.txt"
TASK="$TMP/task.txt"
PATCH="$TMP/patch.diff"

cleanup() {
    echo
    echo "Stopping preview servers..."

    [[ -n "${OLD_SERVER_PID:-}" ]] &&
        kill "$OLD_SERVER_PID" 2>/dev/null || true

    [[ -n "${NEW_SERVER_PID:-}" ]] &&
        kill "$NEW_SERVER_PID" 2>/dev/null || true

    echo "Cleaning up temporary directories..."
    rm -rf "$TMP"
}
trap cleanup EXIT

cd "$REPO"

if [[ ! -f index.html ]]; then
    echo "Missing index.html."
    exit 1
fi

echo "======================================"
echo "       WEBSITE CHANGE AUTOMATION"
echo "======================================"
echo

# Get the task.
read -r -p "Describe the website change: " TASK_TEXT

if [[ -z "$TASK_TEXT" ]]; then
    echo "No task specified."
    exit 1
fi

printf '%s\n' "$TASK_TEXT" > "$TASK"

# Open Claude in the browser
brave_open https://claude.ai/new &

# Construct the prompt.
{
    printf '%s\n' "$HEADER"

    echo
    echo "======================================"
    echo "TASK"
    echo "======================================"
    cat "$TASK"

    echo
    echo "======================================"
    echo "IMAGE INVENTORY"
    echo "======================================"

    if [[ -d images ]]; then
        while IFS= read -r -d '' img; do
            if command -v identify >/dev/null; then
                dimensions="$(identify -ping -format '%wx%h' \
                    "$img" 2>/dev/null || echo 'unknown')"
            else
                dimensions="unknown"
            fi

            printf '%s (%s)\n' "$img" "$dimensions"
        done < <(find images -type f -print0 | sort -z)
    else
        echo "No images directory."
    fi

    echo
    echo "======================================"
    echo "CURRENT INDEX.HTML"
    echo "======================================"
    cat index.html

} > "$PROMPT"

# Copy prompt to clipboard.
clipboard_write < "$PROMPT"

echo
echo "Claude prompt copied to clipboard."
echo
echo "Paste it into Claude."
echo "Copy Claude's resulting git diff."
echo

# Return a SHA256 hash of the clipboard.
clipboard_hash() {
    clipboard_read | sha256sum | awk '{print $1}'
}

# Wait until clipboard contains a new Git diff.

wait_for_diff() {
    local previous_hash="$1"
    local current_hash
    local contents
    local error_file="$TMP/git-apply-error.txt"

    while true; do
        current_hash="$(clipboard_hash)"

        if [[ "$current_hash" != "$previous_hash" ]]; then
            contents="$(clipboard_read)"

            if grep -qE '^diff --git ' <<< "$contents"; then
                printf '%s\n' "$contents" > "$PATCH"

                # Remove optional Markdown fences.
                if head -n 1 "$PATCH" | grep -q '^```'; then
                    sed -i '1d' "$PATCH"
                    sed -i '${/^```$/d;}' "$PATCH"
                fi

                echo
                echo "Git diff detected in clipboard."
                echo "Checking whether the patch can be applied..."

                if git apply --check "$PATCH" 2>"$error_file"; then
                    echo "Patch is valid."
                    return 0
                else
                    echo
                    echo "======================================"
                    echo "ERROR: GIT PATCH CANNOT BE APPLIED"
                    echo "======================================"
                    cat "$error_file"
                    echo "======================================"
                    echo
                    echo "Please correct the diff in Claude"
                    echo "and copy the new version to the clipboard."
                    echo

                    previous_hash="$current_hash"
                fi
            fi
        fi

        sleep "$POLL_INTERVAL"
    done
}


# Create the old and new website snapshots.
create_snapshots() {
    rm -rf "$OLD" "$NEW"
    mkdir -p "$OLD" "$NEW"

    echo "Creating old website snapshot..."

    git archive HEAD | tar -x -C "$OLD"

    echo "Creating new website snapshot..."

    # Include tracked files and staged additions.
    # Exclude untracked files.
    while IFS= read -r -d '' file; do
        if [[ -e "$file" || -L "$file" ]]; then
            cp -a --parents -- "$file" "$NEW"
        fi
    done < <(git ls-files -z)

    echo
    echo "Untracked files (NOT included in preview):"

    git ls-files --others --exclude-standard

    echo
    echo "Staged changes:"
    git diff --cached --stat

    echo
    echo "Unstaged changes:"
    git diff --stat

}

# Open both versions using local HTTP servers.
open_previews() {
    echo "Starting local preview servers..."

    # Old website on port 8080.
    python3 -m http.server 8080 \
        --directory "$OLD" \
        > "$TMP/server-old.log" 2>&1 &

    OLD_SERVER_PID=$!

    # New website on port 8081.
    python3 -m http.server 8081 \
        --directory "$NEW" \
        > "$TMP/server-new.log" 2>&1 &

    NEW_SERVER_PID=$!

    # Give servers time to start.
    sleep 1

    # Check that both servers are running.
    if ! kill -0 "$OLD_SERVER_PID" 2>/dev/null ||
       ! kill -0 "$NEW_SERVER_PID" 2>/dev/null; then
        echo "Error: Could not start preview servers."
        cat "$TMP/server-old.log"
        cat "$TMP/server-new.log"
        return 1
    fi

    echo "Old version: http://localhost:8080"
    echo "New version: http://localhost:8081"

    # Open both previews in Brave.
    brave_open --new-window http://localhost:8080 &

    sleep 1

    brave_open --new-window http://localhost:8081 &
}

# Show the full Git diff.
show_diff() {
    echo
    echo "======================================"
    echo "GIT DIFF"
    echo "======================================"

    git --no-pager diff HEAD --stat
    git --no-pager diff HEAD
}

# Build a commit message from the original task.
commit_changes() {
    local first rest

    # First sentence becomes the commit subject.
    # Remaining text becomes the commit body.
    first="$(python3 - "$TASK" <<'PY'
import re, sys
text = open(sys.argv[1]).read().strip()
m = re.search(r'^(.*?)[.!?](?:\s|$)', text, re.S)
print((m.group(1) if m else text).strip())
PY
)"

    rest="$(python3 - "$TASK" <<'PY'
import re, sys
text = open(sys.argv[1]).read().strip()
m = re.search(r'^[^.!?]*[.!?]\s*', text, re.S)
print(text[m.end():].strip() if m else "")
PY
)"

    echo
    echo "Commit subject: $first"
    echo
    echo "Commit body: $rest"
    echo

    read -r -p "Proceed with commit and push? [y/N] " confirm

    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo "Commit cancelled."
        return 1
    fi

    # Stage modifications and deletions of tracked files.
    # Do NOT automatically add untracked files.
    git add -u
	git add index.html
	git add images

    if [[ -n "$rest" ]]; then
        git commit -m "$first" -m "$rest"
    else
        git commit -m "$first"
    fi

    git push "$REMOTE" "$BRANCH"

    echo
    echo "Changes committed and pushed successfully!"
    return 0
}

# Initial clipboard baseline.
BASELINE="$(clipboard_hash)"

# Main review loop.
while true; do

    echo
    echo "Waiting for a new Claude diff..."
    echo "Press Ctrl+C to abort."

    wait_for_diff "$BASELINE"

    # Remember this clipboard version so a subsequent Claude
    # response must actually change the clipboard.
    BASELINE="$(clipboard_hash)"

    echo
    echo "Applying patch..."

    git apply "$PATCH"

    echo "Patch applied successfully."

    create_snapshots
    open_previews
    show_diff

    echo
    echo "======================================"
    echo "Do you accept these changes?"
    echo "======================================"
    echo
    echo "y = Accept and commit"
    echo "n = Reject and wait for another Claude diff"
    echo "q = Quit without committing"
    echo

    read -r -p "Your choice: " choice

    case "$choice" in

        y|Y)
            if commit_changes; then
                break
            fi
            ;;

        n|N)
            echo
            echo "Changes rejected."
            echo "Tell Claude what to change and copy its new diff."
            echo "Waiting for the next clipboard update..."

            # Next patch is applied on top of the current working tree.
            ;;

        q|Q)
            echo "Exiting without committing."
            break
            ;;

        *)
            echo "Invalid choice."
            ;;
    esac

done

