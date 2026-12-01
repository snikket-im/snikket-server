--luacheck: ignore 143/module

local http_formdecode = require "prosody.net.http".formdecode;
local usermanager = require "prosody.core.usermanager";
local secure_equals = require "prosody.util.hashes".equals;

local secret = module:get_option_string("invites_bootstrap_secret");
local bootstrap_invite_ttl = module:get_option_number("invites_bootstrap_ttl");

if not secret then return; end

local invites = module:depends("invites");
module:depends("http");

local function get_admins()
	return usermanager.get_users_with_role("prosody:admin", module.host) or {};
end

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

local function handle_request(event)
	local query_params = http_formdecode(event.request.url.query or "");

	if not query_params.token or not secure_equals(query_params.token, secret) then
		return 403;
	end

	if #get_admins() > 0 then
		return 409; -- Already bootstrapped
	end

	return handle_bootstrap(event);
end

module:provides("http", {
	route = {
		GET = handle_request;
	};
});
