local data_path = "/snikket/prosody";

local vhost = {
	"accounts";
	"accounts_cleanup";
	"account_activity";
	"account_details";
	"account_flags";
	"account_roles";
	"auth_tokens";
	"roster";
	"vcard";
	"private";
	"blocklist";
	"privacy";
	"archive-archive";
	"archive_cleanup";
	"archive_prefs";
	"offline-archive";
	"offline_cleanup";
	"audit-archive";
	"audit_status";
	"firewall_marks";
	"pubsub_nodes-pubsub";
	"pep-pubsub";
	"cron";
	"fast_tokens";
	"clients";
	"cloud_notify";
	"push2_registrations";
	"portal_login_client";
	"smacks_h";
	"lastlog2";
	"invite_token";
	"invite_api_keys";
	"invites_tracking";
	"invites_bootstrap";
	"update_notifications";
	"groups";
	"group_info";
}
local muc = {
	"persistent";
	"config";
	"state";
	"muc_log-archive";
	"muc_log_cleanup";
	"vcard_muc";
	"cron";
};
local upload = {
	"uploads-archive";
	"upload_stats";
	"cron";
}

local hosts = {
	-- Real domain subsituted from entrypoint.sh
	["SNIKKET_DOMAIN"] = vhost;
	["share.SNIKKET_DOMAIN"] = upload;
	["groups.SNIKKET_DOMAIN"] = muc;
}

files {
	hosts = hosts;
	type = "internal";
	path = "/snikket/prosody";
}

sqlite {
	hosts = hosts;
	type = "sql";
	driver = "SQLite3";
	database = "/snikket/prosody/prosody.sqlite";
}

-- Where the conversion from files writes to. The entrypoint renames it to
-- prosody.sqlite once the conversion has finished, so an interrupted
-- conversion starts again instead of leaving a partial database behind.
-- For the same reason it does not need to wait for the disk after every row.
sqlite_new {
	hosts = hosts;
	type = "sql";
	driver = "SQLite3";
	database = "/snikket/prosody/prosody.sqlite.new";
	config = { sqlite_tune = "fast" };
}
