--luacheck: ignore 143/module

local http_formdecode = require "prosody.net.http".formdecode;
local usermanager = require "prosody.core.usermanager";
local st = require "prosody.util.stanza";
local id = require "prosody.util.id";
local jid = require "prosody.util.jid";
local nodeprep = require "prosody.util.encodings".stringprep.nodeprep;
local hashes = require "prosody.util.hashes";
local secure_equals, hmac_sha256 = hashes.equals, hashes.hmac_sha256;

-- When no admin account exists, bootstrap creates or returns a pending admin invite
-- When an admin account exists, bootstrap fails, unless it is a reset request
-- and there are no active admins on the instance.

local secret = module:get_option_string("invites_bootstrap_secret");
local bootstrap_invite_ttl = module:get_option_number("invites_bootstrap_ttl");

local recovery_enabled = module:get_option_boolean("invites_bootstrap_recovery", false);
local recovery_inactive_period = module:get_option_number("invites_bootstrap_recovery_inactive_period", 86400);
local recovery_reset_ttl = module:get_option_number("invites_bootstrap_recovery_ttl", 3 * 86400);
local recovery_max_failures = module:get_option_number("invites_bootstrap_recovery_max_failures", 3);
local recovery_failure_period = module:get_option_number("invites_bootstrap_recovery_failure_period", 86400);

local get_last_active = module:depends("account_activity").get_last_active;

local function get_admins()
	return usermanager.get_users_with_role("prosody:admin", module.host) or {};
end

-- Whether any admin has been active within recovery_inactive_period
function is_any_admin_active() --luacheck: ignore 131/is_any_admin_active
	local now = os.time();
	for _, username in ipairs(get_admins()) do
		local last_active = get_last_active(username);
		if not last_active then
			local account_info = usermanager.get_account_info(username, module.host);
			last_active = account_info and account_info.created;
		end
		if not last_active or (now - last_active) < recovery_inactive_period then
			return true;
		end
	end
	return false;
end

if not secret then return; end

-- The bootstrap-only token is derived from the secret, and can only be used
-- for initial bootstrap (i.e. not recovery)
local bootstrap_only_token = hmac_sha256(secret, "bootstrap", true);
local recovery_store = module:open_store("invites_bootstrap");

local invites = module:depends("invites");
module:depends("audit");
module:depends("http");

--- Bootstrap

local function pending_admin_invite()
	for _, invite in invites.pending_account_invites() do
		local roles = invite.additional_data and invite.additional_data.roles;
		for _, role in ipairs(roles or {}) do
			if role == "prosody:admin" then
				return invite;
			end
		end
	end
end

local function handle_bootstrap(event)
	local invite = pending_admin_invite();
	if not invite then
		local invite_err;
		invite, invite_err = invites.create_account(nil, {
			roles = { "prosody:admin" };
			groups = { "default" };
			source = "api/token/bootstrap";
		}, bootstrap_invite_ttl);
		if not invite then
			module:log("error", "Failed to create bootstrap invite! %s", invite_err);
			return 500;
		end
		module:log("info", "Created admin invite for bootstrap");
	end

	event.response.headers.Location = invite.landing_page or invite.uri;
	return 303;
end

--- Recovery

local function is_admin(username)
	for _, admin in ipairs(get_admins()) do
		if admin == username then
			return true;
		end
	end
	return false;
end

local function recent_failures(failures)
	local cutoff = os.time() - recovery_failure_period;
	local kept = {};
	for _, timestamp in ipairs(failures or {}) do
		if timestamp > cutoff then
			table.insert(kept, timestamp);
		end
	end
	return kept;
end

local function audit_recovery(username, event_type, reason)
	module:audit(username and jid.join(username, module.host), event_type, {
		custom = {
			st.stanza("recovery", {
				xmlns = "xmpp:prosody.im/audit";
				username = username;
				reason = reason;
			});
		};
	});
end

local function notify_admins(username)
	local text = ("A password reset link for the admin account '%s' was created by the "
		.."system to recover access to your instance. If you did not request this, "
		.."contact support immediately."):format(username);
	for _, admin in ipairs(get_admins()) do
		module:send(st.message({
			from = module.host;
			to = jid.join(admin, module.host);
			type = "chat";
			id = id.short();
		}):text_tag("body", text));
	end
end

local function handle_recovery(event, username)
	local state = recovery_store:get("recovery") or {};
	state.failures = recent_failures(state.failures);
	state.resets = state.resets or {};

	if #state.failures >= recovery_max_failures then
		module:log("warn", "Refusing recovery request for '%s': too many recent failures", username);
		return 429;
	end

	local refusal;
	if not is_admin(username) then
		refusal = "not-an-admin-account";
	elseif is_any_admin_active() then
		refusal = "admin-recently-active";
	end
	if refusal then
		module:log("warn", "Refusing recovery request for '%s': %s", username, refusal);
		audit_recovery(nil, "invites_bootstrap/recovery-refused", refusal);
		table.insert(state.failures, os.time());
		local ok, err = recovery_store:set("recovery", state);
		if not ok then
			module:log("error", "Failed to store recovery state: %s", err);
			return 500;
		end
		-- We don't actually return the refusal reason, to prevent username
		-- enumeration, etc.
		return 409;
	end

	-- Reuse a pending (unexpired, unused) reset rather than creating another
	local pending = state.resets[username];
	if pending and invites.get_account_invite_info(pending.token) then
		event.response.headers.Location = pending.link;
		return 303;
	end

	local invite, invite_err = invites.create_account_reset(username, recovery_reset_ttl);
	if not invite then
		module:log("error", "Failed to create recovery reset invite! %s", invite_err);
		return 500;
	end
	local link = invite.landing_page or invite.uri;

	state.resets[username] = {
		token = invite.token;
		link = link;
		timestamp = os.time();
	};
	local ok, err = recovery_store:set("recovery", state);
	if not ok then
		module:log("error", "Failed to store recovery state: %s", err);
		return 500;
	end

	module:log("info", "Issued recovery password reset for admin '%s'", username);
	audit_recovery(username, "invites_bootstrap/recovery-reset");
	notify_admins(username);

	event.response.headers.Location = link;
	return 303;
end

-- Responses: 303 with the invite or reset link in Location; 403 bad token;
-- 410 bootstrap-only token but the instance already has an admin; 404
-- instance already has an admin and recovery is not enabled; 400 recovery
-- requires a username; 409 recovery refused; 429 too many refused requests.
local function handle_request(event)
	local query_params = http_formdecode(event.request.url.query or "");
	local token = query_params.token;

	local bootstrap_only;
	if not token then
		return 403;
	elseif secure_equals(token, secret) then
		bootstrap_only = false;
	elseif secure_equals(token, bootstrap_only_token) then
		bootstrap_only = true;
	else
		return 403;
	end

	if #get_admins() == 0 then
		return handle_bootstrap(event);
	end

	if bootstrap_only then
		module:log("warn", "Refusing bootstrap request: instance already has an admin account");
		return 410;
	end

	if not recovery_enabled then
		return 404;
	end

	local username = query_params.username and nodeprep(query_params.username);
	if not username or username == "" then
		return 400;
	end

	return handle_recovery(event, username);
end

module:provides("http", {
	route = {
		GET = handle_request;
	};
});
