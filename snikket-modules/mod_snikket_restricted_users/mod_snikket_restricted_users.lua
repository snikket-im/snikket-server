local jid = require "prosody.util.jid";
local st = require "prosody.util.stanza";
local um_get_jid_role = require "prosody.core.usermanager".get_jid_role;

local err_msg = "Communication with remote domains is not permitted";

local function load_groups_host(module)
	local primary_host = module.host:gsub("^%a+%.", "");

	local function is_restricted(user_jid)
		local role = um_get_jid_role(user_jid, primary_host);
		return not role or role.name == "prosody:restricted";
	end

	local function restricted_remote_action(actor, target)
		return actor and jid.host(actor) == primary_host
			and not prosody.hosts[jid.host(target)] and is_restricted(actor);
	end

	-- Don't allow restricted users to invite external users to MUCs
	module:hook("muc-pre-invite", function (event)
		local stanza = event.stanza;
		local invite = stanza:get_child("x", "http://jabber.org/protocol/muc#user"):get_child("invite");
		if restricted_remote_action(stanza.attr.from, jid.prep(invite.attr.to)) then
			event.origin.send(st.error_reply(stanza, "auth", "forbidden", err_msg));
			return true;
		end
	end);

	-- Don't allow restricted users to add external users as MUC members
	-- (this may generate notifications to the remote JID, for example)
	module:hook("muc-pre-set-affiliation", function (event)
		if restricted_remote_action(event.actor, event.jid) then
			event.allowed = false;
			event.error = { type = "auth"; condition = "forbidden", text = err_msg };
			return true;
		end
	end);

	module:hook("muc-config-submitted/muc#roomconfig_publicroom", function (event)
		if not is_restricted(event.actor) then return; end
		-- Don't allow modification of this value by restricted users
		return true;
	end, 5);

	module:hook("muc-config-form", function (event)
		if not is_restricted(event.actor) then return; end -- Don't restrict admins
		-- Hide the option from the config form for restricted users
		local form = event.form;
		for i = #form, 1, -1 do
			if form[i].name == "muc#roomconfig_publicroom" then
				table.remove(form, i);
			end
		end
	end);
end

if module:get_host_type() == "component" and module:get_option_string("component_module") == "muc" then
	load_groups_host(module);
end
