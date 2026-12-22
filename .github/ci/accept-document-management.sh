#!/usr/bin/env bash
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true ]]
source_dir="$(pwd)"
bench_path="${RUNNER_TEMP:?}/document-management-bench"
site=ci.test
admin_password=ci-document-administrator

case "${1:-}" in
  compatibility)
    MYSQL_PWD=ci mariadb -h 127.0.0.1 -P "${CI_DB_PORT:?}" -u root \
      -e "SET GLOBAL character_set_server='utf8mb4'; SET GLOBAL collation_server='utf8mb4_unicode_ci';"
    bench init --python "$(command -v python)" \
      --frappe-path https://github.com/Dinext-pro/dinext_platform.git \
      --frappe-branch dinext/v15.123.1-dinext.1 --skip-redis-config-generation --skip-assets "$bench_path"
    cd "$bench_path"
    test "$(git -C apps/frappe rev-parse HEAD)" = ef1718195cf9be3c9aef0d6b34351374a3e10bf7
    mkdir apps/document_management
    git -C "$source_dir" archive HEAD | tar -xf - -C apps/document_management
    torch_cpu='torch==2.16.0+cpu'
    env/bin/pip install --index-url https://download.pytorch.org/whl/cpu "$torch_cpu"
    env/bin/pip install -e apps/frappe -e apps/document_management "$torch_cpu"
    env/bin/pip check
    printf '\n%s\n' document_management >> sites/apps.txt
    for role in cache queue socketio; do
      bench set-config -g "redis_$role" "redis://127.0.0.1:${CI_REDIS_PORT:?}"
    done
    bench set-config -g --parse disable_scheduler 1
    bench set-config -g --parse mute_emails 1
    bench new-site "$site" --db-host 127.0.0.1 --db-port "$CI_DB_PORT" \
      --db-root-password ci --mariadb-user-host-login-scope '%' --admin-password "$admin_password" --set-default
    bench --site "$site" install-app document_management
    bench --site "$site" migrate
    bench --site "$site" execute frappe.get_installed_apps | jq -e 'sort == ["document_management", "frappe"]'
    # Complete the browser fixture with the same setup path as a normal Desk login.
    bench --site "$site" execute frappe.desk.page.setup_wizard.setup_wizard.setup_complete \
      --args '[{"enable_telemetry": 0}]'
    bench --site "$site" execute frappe.is_setup_complete | jq -e '. == true'
    bench build --apps frappe,document_management
    ;;
  cypress)
    printf '%s\n' "127.0.0.1 $site" | sudo tee -a /etc/hosts >/dev/null
    (
      cd "$bench_path"
      exec bench --site "$site" serve --port 18080 --noreload
    ) > "$RUNNER_TEMP/document-management-server.log" 2>&1 &
    bench_pid=$!
    trap 'kill "$bench_pid" 2>/dev/null || true' EXIT
    url="http://$site:18080"
    for attempt in {1..40}; do
      if curl --silent --fail --max-time 3 "$url/api/method/ping" | jq -e '.message == "pong"' >/dev/null; then
        break
      fi
      sleep 1
    done
    curl --silent --fail --max-time 5 "$url/api/method/ping" | jq -e '.message == "pong"'
    if ! CYPRESS_adminPassword="$admin_password" npx --yes cypress@13.17.0 run --config "baseUrl=$url"; then
      tail -n 100 "$RUNNER_TEMP/document-management-server.log"
      exit 1
    fi
    ;;
  *)
    exit 2
    ;;
esac
