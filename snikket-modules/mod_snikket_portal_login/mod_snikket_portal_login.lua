-- Lets an authenticated XMPP client sign in to the web portal.
--
-- An ad-hoc command returns a link to the portal carrying a single-use,
-- short-lived OAuth2 authorization code. The code is bound to the portal's
-- OAuth2 client, so only the portal can exchange it for an access token.
--
-- For that to work, this module and the portal must agree on the client. The
-- client is therefore created here, and the portal fetches its credentials
-- from the (internal-only) HTTP endpoint below instead of registering its own.

local json = require "prosody.util.json";
local st = require "prosody.util.stanza";

local adhoc_new = module:require("adhoc").new;
local oauth2 = module:depends("http_oauth2");

-- How long a link remains valid. It is normally opened immediately.
local link_ttl = module:get_option_period("portal_login_link_ttl", 120);

local client_store = module:open_store("portal_login_client");

-- Bump this when changing the metadata below, to replace the stored client
local client_version = 1;

local function new_client_metadata()
	return {
		client_name = "Snikket web portal";
		client_uri = "https://"..module.host;
		-- Must match the path of the portal's login link handler
		redirect_uris = { "https://"..module.host.."/login_result" };
		application_type = "web";
		grant_types = { "password"; "authorization_code" };
		response_types = { "code" };
		token_endpoint_auth_method = "client_secret_basic";
		scope = "prosody:restricted prosody:registered prosody:admin";
		software_id = "22aa246e-4373-51cb-bcaa-9f73bb235b84"; -- web-portal.snikket.org
	};
end

local portal_client;

local function get_portal_client()
	if portal_client then
		return portal_client;
	end

	local stored = client_store:get(nil);
	if stored and stored.version == client_version and oauth2.check_client(stored.client_id) then
		portal_client = stored;
		return portal_client;
	end

	local client, err = oauth2.create_client(new_client_metadata());
	if not client then
		return nil, err;
	end

	local new_client = {
		version = client_version;
		client_id = client.client_id;
		client_secret = client.client_secret;
	};
	local ok, store_err = client_store:set(nil, new_client);
	if not ok then
		return nil, store_err;
	end
	module:log("info", "Created OAuth2 client for the web portal");
	portal_client = new_client;
	return portal_client;
end

module:provides("http", {
	default_path = "/portal_login";
	route = {
		-- Not reachable from outside: the web proxy does not forward this path
		["POST /client"] = function ()
			local client, err = get_portal_client();
			if not client then
				module:log("error", "Unable to provide web portal client: %s", err);
				return 500;
			end
			return {
				status_code = 200;
				headers = { content_type = "application/json"; cache_control = "no-store" };
				body = json.encode({ client_id = client.client_id; client_secret = client.client_secret });
			};
		end;
	};
});

local function create_login_link(session)
	-- Never grant the portal more than the requesting session has
	local role = session.role and session.role.name;
	if session.type ~= "c2s" or not session.username or not role then
		return nil, "session not eligible";
	end

	local client, err = get_portal_client();
	if not client then
		return nil, err;
	end

	return oauth2.create_authorization_code(client.client_id, session.username.."@"..session.host, role, {
		code_ttl = link_ttl;
		require_role = true;
	});
end

-- The node name is the one clients already look for
module:provides("adhoc", adhoc_new("Web portal", "admin", function (_, data)
	local link, err = create_login_link(data.origin);
	if not link then
		module:log("warn", "Unable to create web portal login link for %s: %s", data.from, err);
		return { status = "completed"; error = { message = "Unable to create a login link" } };
	end
	module:log("info", "Created web portal login link for %s", data.from);
	return {
		status = "completed";
		other = st.stanza("x", { xmlns = "jabber:x:oob" }):text_tag("url", link);
	};
end, "local_user"));
