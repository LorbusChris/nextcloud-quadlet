#!/usr/bin/env bash
set -xu

nextcloud_init() {
    # Wait for the server container to come up -- and, after an image update,
    # to finish the `occ upgrade` its entrypoint runs -- before touching
    # anything.
    #
    # Bounded, for two reasons. An instance stuck in maintenance mode never
    # reaches status 0, so an unbounded loop would spin forever. And each poll
    # forks PHP and bootstraps all of Nextcloud, so keep the interval generous.
    #
    # 25m stays inside the unit's TimeoutStartSec=1800 so we exit with a
    # useful message instead of being SIGKILLed anonymously.
    local deadline=$(( SECONDS + 1500 ))
    while true; do
        nextcloud_status
        if [[ $rc == 0 ]]; then
            break
        fi
        if (( SECONDS >= deadline )); then
            echo "nextcloud not ready after 25m (last status: $rc); giving up." >&2
            if [[ $rc == 1 ]]; then
                echo "status 1 means maintenance mode is still on. If no upgrade" >&2
                echo "is running, clear it with: occ maintenance:mode --off" >&2
            fi
            exit 1
        fi
        sleep 15
    done

    NC_IS_INSTALLED=$(php occ status | grep "installed: true" -c)
    if [[ $NC_IS_INSTALLED != 0 ]]; then
        nextcloud_enforce_settings
        echo "nextcloud already installed, skipping init."
        exit 0
    fi

    echo "nextcloud init started"

    php occ maintenance:install \
        --admin-user    "admin" \
        --admin-pass    "$NC_ADMIN_PASSWORD" \
        --database      "mysql" \
        --database-host "nextcloud-db" \
        --database-port "3306" \
        --database-name "nextcloud" \
        --database-user "nextcloud" \
        --database-pass "$NC_DB_PASSWORD"

    NC_DOMAIN_IDX=0
    for DOMAIN in "${NC_TRUSTED_DOMAINS[@]}"; do
        DOMAIN=$(echo "$DOMAIN" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        php occ config:system:set trusted_domains "$NC_DOMAIN_IDX" --value="$DOMAIN"
        if [[ $NC_DOMAIN_IDX == 0 ]]; then
                CLI_URL=${DOMAIN}
        fi
        NC_DOMAIN_IDX=$NC_DOMAIN_IDX+1
    done

    NC_PROXY_IDX=0
    for PROXY in "${NC_TRUSTED_PROXIES[@]}"; do
        PROXY=$(echo "$PROXY" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        php occ config:system:set trusted_proxies "$NC_PROXY_IDX" --value="$PROXY"
        NC_PROXY_IDX=$NC_PROXY_IDX+1
    done

    php occ config:system:set default_language --value="${NC_DEFAULT_LANGUAGE}"
    php occ config:system:set default_locale --value="${NC_DEFAULT_LOCALE}"
    php occ config:system:set default_phone_region --value="${NC_DEFAULT_PHONE_REGION}"
    php occ config:system:set default_timezone --value="${NC_DEFAULT_TIMEZONE}"

    php occ config:system:set overwriteprotocol --value="https"
    php occ config:system:set overwrite.cli.url --value="https://${CLI_URL}:8000"
    php occ config:system:set updatechecker --type=boolean --value="false"
    php occ config:system:set upgrade.disable-web --type=boolean --value="true"
    php occ config:system:set redis host --value="nextcloud-valkey"
    php occ config:system:set redis port --value="6379"
    php occ config:system:set memcache.local --value="\OC\Memcache\APCu"
    php occ config:system:set memcache.distributed --value="\OC\Memcache\Redis"
    php occ config:system:set memcache.locking --value="\OC\Memcache\Redis"
    nextcloud_enforce_settings

    php occ app:install serverinfo
    php occ app:enable serverinfo

    #php occ app:install integration_mastodon
    #php occ app:enable integration_mastodon

    #php occ app:install integration_github
    #php occ app:enable integration_github

    #php occ app:install user_oidc
    #php occ app:enable user_oidc

    #php occ app:install twofactor_totp
    #php occ app:enable twofactor_totp

    #php occ app:install files_antivirus
    #php occ app:enable files_antivirus

    #php occ app:install files_accesscontrol
    #php occ app:enable files_accesscontrol

    #php occ app:install solid
    #php occ app:enable solid

    php occ app:install socialsharing_email
    php occ app:enable socialsharing_email

    php occ app:install ransomware_protection
    php occ app:enable ransomware_protection

    php occ app:install groupfolders
    php occ app:enable groupfolders

    php occ app:install quota_warning
    php occ app:enable quota_warning

    php occ app:install passman
    php occ app:enable passman

    php occ app:install bookmarks
    php occ app:enable bookmarks

    php occ app:install calendar
    php occ app:enable calendar

    php occ app:install contacts
    php occ app:enable contacts

    php occ app:install mail
    php occ app:enable mail

    php occ app:install tasks
    php occ app:enable tasks

    php occ app:install deck
    php occ app:enable deck

    php occ app:install notes
    php occ app:enable notes

    php occ app:install polls
    php occ app:enable polls

    php occ app:install forms
    php occ app:enable forms

    php occ app:install news
    php occ app:enable news

    php occ app:install maps
    php occ app:enable maps

    php occ app:install collectives
    php occ app:enable collectives

    php occ app:install whiteboard
    php occ app:enable whiteboard

    php occ app:install cookbook
    php occ app:enable cookbook

    php occ app:install richdocuments
    php occ app:enable richdocuments
    php occ config:system:set allow_local_remote_servers --value true --type bool
    php occ config:app:set richdocuments wopi_allowlist --value="192.168.27.0/24"
    # uncomment next line if using a self-signed certificate
    #php occ config:app:set richdocuments disable_certificate_verification --value "yes"
    php occ rich:setup -w "https://${CLI_URL}:9000" -c "https://${CLI_URL}:8000"

    php occ app:list
    php occ app:update --all

    echo "nextcloud init done"
}

# Settings applied on every start, not only at installation. A value changed
# by hand, such as a log level raised for debugging, goes back on the next
# start.
nextcloud_enforce_settings() {
    php occ config:system:set loglevel --value="${NC_LOGLEVEL:-2}" --type=integer
}

nextcloud_upgrade() {
    php occ check
    php occ status -v
    php occ app:list

    UPGRADE_LOGFILE="/var/log/nextcloud-upgrade_$(date +%y_%m_%d).log"

    # Capture this run on its own before appending to the day's log. The old
    # code parsed the appended file, so a second run on the same day
    # re-processed the first run's failures.
    local run_log
    run_log=$(mktemp)

    php occ upgrade 2>&1 | tee "$run_log"
    # $? after a pipe is tee's status, which is ~always 0. The upgrade's real
    # status is PIPESTATUS[0]. Without this, a failed upgrade returned success
    # and its "Update failed" only showed up in the log.
    local upgrade_rc=${PIPESTATUS[0]}
    cat "$run_log" >> "$UPGRADE_LOGFILE"

    local failed=()
    local app_id
    while IFS= read -r app_id; do
        [[ -n $app_id ]] || continue
        php occ app:enable "$app_id" \
            || php occ app:install "$app_id" \
            || failed+=("$app_id")
    done < <(grep "Disabled incompatible app:" "$run_log" \
                | cut -d ":" -f 2 \
                | grep -Eo "[a-z]+[a-z0-9_]*[a-z0-9]+")

    rm -f "$run_log"

    echo "nextcloud upgrade done. logs in $UPGRADE_LOGFILE"

    # Report rather than swallow: apps left disabled by a failed upgrade
    # otherwise go unnoticed.
    if [[ $upgrade_rc != 0 ]]; then
        echo "occ upgrade exited $upgrade_rc -- see $UPGRADE_LOGFILE" >&2
    fi
    if [[ ${#failed[@]} -gt 0 ]]; then
        echo "could not re-enable after upgrade: ${failed[*]}" >&2
        echo "these apps are left DISABLED and need re-enabling by hand" >&2
    fi
    if [[ $upgrade_rc != 0 || ${#failed[@]} -gt 0 ]]; then
        return 1
    fi
}

nextcloud_periodic() {
    nextcloud_status
    if [[ $rc == 2 ]]; then
        # Do NOT upgrade from here. The nextcloud image's own entrypoint
        # upgrades on container start, and a second concurrent `occ upgrade`
        # races it and can leave the instance stuck in maintenance mode. Skip
        # this run and let the entrypoint finish.
        echo "nextcloud needs upgrade; the server entrypoint owns that. skipping cron run."
        exit 0
    elif [[ $rc == 1 ]]; then
        # Expected during any upgrade window; not a cron failure.
        echo "nextcloud in maintenance mode. skipping cron run."
        exit 0
    elif [[ $rc != 0 ]]; then
        echo "nextcloud error $rc. exiting"
        exit $rc
    fi

    echo "nextcloud cron started"

    php -f /var/www/html/cron.php

    echo "nextcloud cron done"
}

nextcloud_status() {
    php occ status -e -v
    rc=$?
    echo "nextcloud status: $rc"
}

if [[ -z $1 ]];
then 
    echo "no command specified"
    exit 33
fi

case "$1" in
    init)
        nextcloud_init
        ;;
    periodic)
        nextcloud_periodic
        ;;
    upgrade)
        # Deliberate, operator-triggered upgrade. Never run this while the
        # server container is starting on a new image -- see nextcloud_periodic.
        nextcloud_upgrade
        ;;
    *)
        echo "supported commands are 'init', 'periodic' and 'upgrade'"
        exit 34
esac
