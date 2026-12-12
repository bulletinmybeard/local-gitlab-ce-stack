#!/bin/sh

CONFIG_SOURCE="/opt/runner-config/config.toml"
CONFIG_DEST="/etc/gitlab-runner/config.toml"
MAX_WAIT=300
METRICS_LISTEN_ADDRESS="0.0.0.0:9252"
REQUEST_CONCURRENCY=2

# Bring a persisted config.toml up to date with what init.sh generates today.
# init.sh exits early once /opt/scripts/.initialized exists, so on upgrades the
# runner would otherwise keep stale settings (no metrics listener, old pinned
# helper image) until the whole stack is re-initialized from scratch.
migrate_config() {
  config="$1"
  [ -f "$config" ] || return 0

  tmp="${config}.migrate.$$"
  cp "$config" "$tmp" || return 1

  # Drop the legacy arch-specific helper image pin (breaks on upgrade).
  grep -v '^[[:space:]]*helper_image[[:space:]]*=' "$tmp" > "${tmp}.new" 2>/dev/null \
    && mv "${tmp}.new" "$tmp"

  # Ensure the global metrics listener exists (must precede the first [table]).
  if ! grep -q '^[[:space:]]*listen_address[[:space:]]*=' "$tmp"; then
    awk -v addr="$METRICS_LISTEN_ADDRESS" '
      !done && /^[[:space:]]*\[/ { print "listen_address = \"" addr "\""; done = 1 }
      { print }
      END { if (!done) print "listen_address = \"" addr "\"" }
    ' "$tmp" > "${tmp}.new" && mv "${tmp}.new" "$tmp"
  fi

  # Ensure request_concurrency on every [[runners]] block.
  awk -v conc="$REQUEST_CONCURRENCY" '
    function flush(   i, found) {
      if (!inblock) return
      found = 0
      for (i = 1; i <= n; i++)
        if (buf[i] ~ /^[[:space:]]*request_concurrency[[:space:]]*=/) found = 1
      print "[[runners]]"
      if (!found) print "  request_concurrency = " conc
      for (i = 1; i <= n; i++) print buf[i]
      inblock = 0
      n = 0
    }
    /^\[\[runners\]\]/ { flush(); inblock = 1; next }
    { if (inblock) buf[++n] = $0; else print }
    END { flush() }
  ' "$tmp" > "${tmp}.new" && mv "${tmp}.new" "$tmp"

  if cmp -s "$config" "$tmp"; then
    rm -f "$tmp"
    echo "Runner configuration is up to date"
  else
    mv "$tmp" "$config"
    echo "Runner configuration migrated (metrics listener / concurrency / helper image)"
    grep -E '^[[:space:]]*(listen_address|request_concurrency)[[:space:]]*=' "$config" || true
  fi
}

echo "Waiting for GitLab to be ready..."
until curl -sf http://gitlab/users/sign_in -o /dev/null; do
  echo "GitLab is not ready yet. Waiting..."
  sleep 10
done
echo "GitLab is ready!"

mkdir -p /etc/gitlab-runner

echo "Waiting for runner configuration from GitLab init..."
waited=0
while [ ! -f "$CONFIG_SOURCE" ] && [ $waited -lt $MAX_WAIT ]; do
  echo "Config not ready yet, waiting... ($waited/$MAX_WAIT seconds)"
  sleep 5
  waited=$((waited + 5))
done

if [ -f "$CONFIG_SOURCE" ]; then
  echo "Runner configuration found, copying to $CONFIG_DEST"
  cp "$CONFIG_SOURCE" "$CONFIG_DEST"
else
  echo "WARNING: Runner configuration not found after ${MAX_WAIT}s"
  echo "Creating minimal config (runners will need manual registration)"
  cat > "$CONFIG_DEST" << 'EOF'
concurrent = 1
check_interval = 0
shutdown_timeout = 0

[session_server]
  session_timeout = 1800
EOF
fi

migrate_config "$CONFIG_DEST"

echo "Configuration loaded:"
grep -c "^\[\[runners\]\]" "$CONFIG_DEST" | xargs -I{} echo "  {} runner(s) configured"

exec gitlab-runner run --user=gitlab-runner --working-directory=/home/gitlab-runner
