#!/bin/bash
# setup-ledmatrix-autoupdate.sh
# Run this on a new Pi to install the LEDMatrix auto-update script and cron job.
# Usage: bash setup-ledmatrix-autoupdate.sh

set -e

LEDMATRIX_DIR="$HOME/LEDMatrix"
SCRIPTS_DIR="$LEDMATRIX_DIR/scripts"
LOGS_DIR="$LEDMATRIX_DIR/logs"
SCRIPT_PATH="$SCRIPTS_DIR/auto_update.sh"
CRON_ENTRY="0 3 * * 0 /bin/bash $SCRIPT_PATH >> $LOGS_DIR/auto_update.log 2>&1"

echo "Setting up LEDMatrix auto-update on $(hostname)..."

# Create directories
mkdir -p "$SCRIPTS_DIR" "$LOGS_DIR"

# Write the auto_update.sh script
cat > "$SCRIPT_PATH" << 'SCRIPT'
#!/bin/bash
# LEDMatrix Auto-Update Script
# Auto-discovers and updates LEDMatrix core plus all installed plugins.
# Cron: 0 3 * * 0 (Sundays at 3:00 AM)

LEDMATRIX_DIR="$HOME/LEDMatrix"
PLUGIN_REPOS_DIR="$LEDMATRIX_DIR/plugin-repos"
LOG_FILE="$LEDMATRIX_DIR/logs/auto_update.log"
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

CORE_REMOTE="https://github.com/ChuckBuilds/LEDMatrix.git"

# Known correct remotes for plugins whose manifests don't carry a repo field.
# Add entries here if a plugin remote ever drifts.
declare -A KNOWN_REMOTES=(
    ["odds-ticker"]="https://github.com/sarjent/ledmatrix-odds-ticker.git"
    ["pga-tour-leaderboard"]="https://github.com/sarjent/ledmatrix-golf.git"
    ["nfl-draft"]="https://github.com/sarjent/ledmatrix-nfl-draft.git"
    ["fly-the-w"]="https://github.com/sarjent/ledmatrix-fly-the-w.git"
)

log() {
    echo "[$TIMESTAMP] $*" | tee -a "$LOG_FILE"
}

# Strip trailing .git and slash for URL comparison
normalize_url() {
    echo "$1" | sed 's|\.git$||;s|/$||'
}

# Read a field from a plugin manifest.json. Returns empty string on failure.
manifest_field() {
    local plugin_dir="$1"
    local field="$2"
    python3 - "$plugin_dir/manifest.json" "$field" << 'PYEOF'
import json, sys
try:
    m = json.load(open(sys.argv[1]))
    print(m.get(sys.argv[2], ""))
except Exception:
    print("")
PYEOF
}

# Pull an existing git repo. Fixes remote if expected_remote is provided.
# Returns: 0=updated, 1=error, 2=no-change
git_pull_plugin() {
    local dir="$1"
    local name="$2"
    local expected_remote="$3"

    if [ -n "$expected_remote" ]; then
        local current_remote
        current_remote=$(git -C "$dir" remote get-url origin 2>/dev/null || echo "")
        if [ "$(normalize_url "$current_remote")" != "$(normalize_url "$expected_remote")" ]; then
            log "  FIX  $name remote: $current_remote -> $expected_remote"
            git -C "$dir" remote set-url origin "$expected_remote"
        fi
    fi

    local before_sha
    before_sha=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "unknown")

    local pull_out pull_rc
    pull_out=$(git -C "$dir" pull --ff-only 2>&1)
    pull_rc=$?

    if [ $pull_rc -eq 0 ]; then
        local after_sha
        after_sha=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "unknown")
        if [ "$before_sha" != "$after_sha" ]; then
            log "  UPDATED $name: ${before_sha:0:7} -> ${after_sha:0:7}"
            return 0
        else
            log "  OK $name (already up to date)"
            return 2
        fi
    else
        log "  ERROR $name pull failed: $pull_out"
        return 1
    fi
}

# Clone a standalone plugin into plugin-repos and replace any existing zip install.
# Returns: 0=cloned, 1=error
clone_plugin() {
    local plugin_id="$1"
    local repo_url="$2"
    local dest="$PLUGIN_REPOS_DIR/$plugin_id"
    local tmp_dir

    log "  CLONE $plugin_id from $repo_url"
    tmp_dir=$(mktemp -d)
    if git clone --depth=1 "$repo_url" "$tmp_dir" >> "$LOG_FILE" 2>&1; then
        rm -rf "$dest"
        mv "$tmp_dir" "$dest"
        log "  CLONED $plugin_id OK"
        return 0
    else
        log "  ERROR $plugin_id clone failed"
        rm -rf "$tmp_dir"
        return 1
    fi
}

main() {
    mkdir -p "$(dirname "$LOG_FILE")"
    log "=============================="
    log "LEDMatrix Auto-Update Started"
    log "=============================="

    local restart_needed=0
    local errors=0
    local rc

    # 1. Update LEDMatrix core
    log ""
    log "1. Updating LEDMatrix core..."

    local current_core_remote
    current_core_remote=$(git -C "$LEDMATRIX_DIR" remote get-url origin 2>/dev/null || echo "")
    if [ "$(normalize_url "$current_core_remote")" != "$(normalize_url "$CORE_REMOTE")" ]; then
        log "  FIX  core remote: $current_core_remote -> $CORE_REMOTE"
        git -C "$LEDMATRIX_DIR" remote set-url origin "$CORE_REMOTE"
    fi

    git_pull_plugin "$LEDMATRIX_DIR" "LEDMatrix-core" ""; rc=$?
    if [ $rc -eq 0 ]; then
        restart_needed=1
        log "   Installing/updating Python dependencies..."
        pip3 install -q -r "$LEDMATRIX_DIR/requirements.txt" --prefer-binary >> "$LOG_FILE" 2>&1 \
            && log "   Dependencies OK" \
            || log "   WARNING: pip install had errors (non-fatal)"
    elif [ $rc -eq 1 ]; then
        errors=$((errors + 1))
    fi

    # 2. Update all installed plugins
    log ""
    log "2. Updating installed plugins..."

    if [ ! -d "$PLUGIN_REPOS_DIR" ]; then
        log "  No plugin-repos directory found — skipping."
    else
        for plugin_dir in "$PLUGIN_REPOS_DIR"/*/; do
            [ -d "$plugin_dir" ] || continue
            plugin_id=$(basename "$plugin_dir")

            local expected_remote="${KNOWN_REMOTES[$plugin_id]:-}"

            if [ -z "$expected_remote" ]; then
                local manifest_repo manifest_path
                manifest_repo=$(manifest_field "$plugin_dir" "repo")
                manifest_path=$(manifest_field "$plugin_dir" "plugin_path")

                if [ -n "$manifest_repo" ] && [ -z "$manifest_path" ]; then
                    expected_remote="$manifest_repo"
                elif [ -n "$manifest_path" ]; then
                    log "  SKIP $plugin_id (monorepo plugin — updates with core)"
                    continue
                fi
            fi

            if [ -d "$plugin_dir/.git" ]; then
                git_pull_plugin "$plugin_dir" "$plugin_id" "$expected_remote"; rc=$?
                if [ $rc -eq 0 ]; then
                    restart_needed=1
                elif [ $rc -eq 1 ]; then
                    errors=$((errors + 1))
                fi

            elif [ -n "$expected_remote" ]; then
                clone_plugin "$plugin_id" "$expected_remote"; rc=$?
                if [ $rc -eq 0 ]; then
                    restart_needed=1
                else
                    errors=$((errors + 1))
                fi
            else
                log "  SKIP $plugin_id (no git repo, no known remote)"
            fi
        done
    fi

    # 3. Restart services if anything changed
    log ""
    log "3. Service restart..."
    if [ $restart_needed -eq 1 ]; then
        log "   Changes detected — restarting ledmatrix.service..."
        sudo /usr/bin/systemctl restart ledmatrix.service \
            && log "   ledmatrix.service restarted OK" \
            || { log "   ERROR: Failed to restart ledmatrix.service"; errors=$((errors + 1)); }

        log "   Restarting ledmatrix-web.service..."
        sudo /usr/bin/systemctl restart ledmatrix-web \
            && log "   ledmatrix-web.service restarted OK" \
            || log "   WARNING: Failed to restart ledmatrix-web.service (non-fatal)"
    else
        log "   No changes — services not restarted"
    fi

    # 4. Summary
    log ""
    log "=============================="
    if [ $errors -eq 0 ]; then
        log "Update complete — no errors"
    else
        log "Update complete — $errors error(s) (check log for details)"
    fi
    log "=============================="

    return 0
}

main "$@"
SCRIPT

chmod +x "$SCRIPT_PATH"
echo "  Written: $SCRIPT_PATH"

# Install cron job (skip if already present)
if crontab -l 2>/dev/null | grep -qF "$SCRIPT_PATH"; then
    echo "  Cron job already present — skipping."
else
    (crontab -l 2>/dev/null; echo "$CRON_ENTRY") | crontab -
    echo "  Cron job installed: $CRON_ENTRY"
fi

echo ""
echo "Done. Auto-update will run every Sunday at 3:00 AM."
echo "To run manually: bash $SCRIPT_PATH"
echo "Log file: $LOGS_DIR/auto_update.log"
