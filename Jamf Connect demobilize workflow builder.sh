#!/bin/bash
#
# Script: Jamf Connect demobilize workflow builder.sh
# Version: 2.0
# Author: Andrew Needham
# Date: 17 Dec 2026 (v1.0: 11 Nov 2021)
#
###################################################################################################
# License information
###################################################################################################
# Copyright 2021
#
# Permission is hereby granted, free of charge, to any person obtaining a copy of this
# software and associated documentation files (the "Software"), to deal in the Software
# without restriction, including without limitation the rights to use, copy, modify, merge,
# publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons
# to whom the Software is furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all copies or
# substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
# INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
# PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
# FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
# OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
# DEALINGS IN THE SOFTWARE.
###################################################################################################
## ABOUT ##
#
# Builds a framework in Jamf Pro to demobilize and migrate computers with mobile accounts for use
# with Jamf Connect.
#
## CHANGES IN 2.0 ##
#
# - Auth: Jamf Pro API client (OAuth client credentials), Jamf Platform API Gateway, or
#   username/password (bearer token). No more basic auth on every call.
# - Check-in, category and script creation use the Jamf Pro API (v3 check-in, v1 categories,
#   v1 scripts). Extension attribute, smart groups, config profile and policies remain Classic API.
# - Token is refreshed automatically before it expires, and invalidated on exit where supported.
# - Fixed: stray ">" in the Trigger script XML, wrong comment/message strings, missing-script
#   checks now happen before anything is created.
#
## INSTRUCTIONS ##
#
# Run using bash "/PATH/TO/SCRIPT". Requires jq (included in macOS 15+).
# The script needs to load other scripts present in the run directory:
#   Demobilize - Helper.sh, Demobilize - Trigger.sh, Demobilize - Migrate.sh
# Please ensure that Terminal has TCC access to the location you are running the script from,
# failure to do so may result in errors.
#
# API client privileges needed (Jamf Pro): Create Categories, Create Scripts,
# Read/Update Check-In (Settings), Create Computer Extension Attributes, Create Smart Computer
# Groups, Create macOS Configuration Profiles, Create Policies.
#
###################################################################################################

## UNVERIFIED ASSUMPTION ##
# Jamf's Platform API Gateway docs cover the Pro API (/pro/v1/...) but do not document how Classic
# API calls are routed. If you use gateway auth, confirm this prefix against your tenant.
## Jamf documents the Classic API as "proclassic" on the gateway, but not whether JSSResource or a
## version segment follows it. The script probes these candidates at start-up (gateway mode only).
GW_CLASSIC_CANDIDATES=("/proclassic/JSSResource" "/proclassic" "/proclassic/v1")
GW_CLASSIC_PREFIX=""

###################################################################################################

if ! command -v jq >/dev/null 2>&1; then
	echo "jq is required but was not found. Install it (macOS 15+ includes it) and re-run."
	exit 1
fi

scriptPath="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit ; pwd -P )"

## Check the companion scripts exist before we create anything
for f in "Demobilize - Helper.sh" "Demobilize - Trigger.sh" "Demobilize - Migrate.sh"; do
	if [[ ! -f "$scriptPath/$f" ]]; then
		echo "$f not found in $scriptPath, exiting"
		exit 1
	fi
done

###################################################################################################
# Prompts
###################################################################################################

PS3="Select an authentication method: "
select opt in "Jamf Pro API client (client ID/secret)" "Jamf Platform API Gateway (client ID/secret)" "Jamf Pro username/password"; do
	case $opt in
		"Jamf Pro API client"*) authMode="pro-client"; break;;
		"Jamf Platform API Gateway"*) authMode="gateway"; break;;
		"Jamf Pro username/password") authMode="pro-user"; break;;
		*) echo "Invalid selection $REPLY";;
	esac
done
echo

jssURL=""; gwBase=""; tenantId=""
case "$authMode" in
	gateway)
		echo "Select your Platform API region (us, eu or apac)"
		read -r region
		gwBase="https://${region}.api.jamfcloud.com"
		echo
		echo "Please enter your Tenant ID (sent as X-Tenant-Id)"
		read -r tenantId
		echo
		echo "Please enter your Platform API client ID"
		read -r clientId
		echo
		echo "Please enter your Platform API client secret"
		read -rs clientSecret
		echo
		;;
	pro-client)
		echo "Please enter your Jamf Pro URL (include https://)"
		read -r jssURL
		echo
		echo "Please enter your API client ID"
		read -r clientId
		echo
		echo "Please enter your API client secret"
		read -rs clientSecret
		echo
		;;
	pro-user)
		echo "Please enter your Jamf Pro URL (include https://)"
		read -r jssURL
		echo
		echo "Please enter your Jamf Pro username"
		read -r apiUser
		echo
		echo "Please enter your Jamf Pro password"
		read -rs apiPass
		echo
		;;
esac

## Strip any trailing slash
jssURL="${jssURL%/}"

PS3="Select a workflow: "
select opt in "Demobilize only" "Demobilize & migrate"; do
	case $opt in
		"Demobilize only")
			echo
			echo "You have selected Demobilize only"
			selection="1"
			break;;
		"Demobilize & migrate")
			echo
			echo "You have selected Demobilize & migrate"
			selection="2"
			break;;
		*)
			echo
			echo "Invalid selection $REPLY"
		;;
	esac
done
echo
echo "Script status message: HTTP status code"
echo "-------------"
echo

###################################################################################################
# Auth + request helpers
###################################################################################################

TOKEN=""
TOKEN_EXP=0
API_CODE=""
API_BODY=""

## Obtain a token for the selected method. Sets TOKEN and TOKEN_EXP (epoch seconds).
getToken(){
	local resp code body expiresIn
	case "$authMode" in
		pro-client)
			resp=$( curl -s -w "##%{http_code}" -X POST "${jssURL}/api/v1/oauth/token" \
				-H "Content-Type: application/x-www-form-urlencoded" \
				--data-urlencode "grant_type=client_credentials" \
				--data-urlencode "client_id=${clientId}" \
				--data-urlencode "client_secret=${clientSecret}" )
			;;
		gateway)
			resp=$( curl -s -w "##%{http_code}" -X POST "${gwBase}/auth/token" \
				-H "Content-Type: application/x-www-form-urlencoded" \
				--data-urlencode "grant_type=client_credentials" \
				--data-urlencode "client_id=${clientId}" \
				--data-urlencode "client_secret=${clientSecret}" )
			;;
		pro-user)
			resp=$( curl -s -w "##%{http_code}" -X POST "${jssURL}/api/v1/auth/token" \
				-u "${apiUser}:${apiPass}" )
			;;
	esac
	code="${resp##*##}"
	body="${resp%##*}"
	if [[ "$code" != "200" ]]; then
		echo "Authentication failed (HTTP $code). Check your credentials/URL and API client privileges."
		exit 1
	fi
	TOKEN=$( echo "$body" | jq -r '.access_token // .token' )
	if [[ "$authMode" == "pro-user" ]]; then
		## Jamf returns an ISO timestamp; we just assume the documented 20 min default minus margin
		expiresIn=1200
	else
		expiresIn=$( echo "$body" | jq -r '.expires_in // 900' )
	fi
	TOKEN_EXP=$(( $(date +%s) + expiresIn ))
}

## Refresh the token if it is within 60 seconds of expiring
ensureToken(){
	if [[ -z "$TOKEN" ]] || (( $(date +%s) >= TOKEN_EXP - 60 )); then
		getToken
	fi
}

## Invalidate a username/password token on exit (OAuth tokens cannot be invalidated)
cleanup(){
	if [[ "$authMode" == "pro-user" && -n "$TOKEN" ]]; then
		curl -s -X POST "${jssURL}/api/v1/auth/invalidate-token" -H "Authorization: Bearer ${TOKEN}" >/dev/null
	fi
}
trap cleanup EXIT

## Build URLs. Pro API: proUrl "v1/categories"   Classic: classicUrl "categories/id/0"
proUrl(){
	if [[ "$authMode" == "gateway" ]]; then
		echo "${gwBase}/pro/$1"
	else
		echo "${jssURL}/api/$1"
	fi
}
classicUrl(){
	if [[ "$authMode" == "gateway" ]]; then
		echo "${gwBase}${GW_CLASSIC_PREFIX}/$1"
	else
		echo "${jssURL}/JSSResource/$1"
	fi
}

## api METHOD URL CONTENT-TYPE [BODY]  ->  sets API_CODE and API_BODY
api(){
	local method="$1" url="$2" ctype="$3" body="${4:-}" out
	local args
	ensureToken
	args=(-s -w "##%{http_code}" -X "$method" -H "Authorization: Bearer ${TOKEN}" -H "Accept: ${ctype}")
	[[ -n "$tenantId" ]] && args+=(-H "X-Tenant-Id: ${tenantId}")
	[[ -n "$body" ]] && args+=(-H "Content-Type: ${ctype}" --data-binary "$body")
	out=$( curl "${args[@]}" "$url" )
	API_CODE="${out##*##}"
	API_BODY="${out%##*}"
}

## step "Success message" "Error message" METHOD URL CONTENT-TYPE BODY OK-CODE
## Retries up to 3 times; does not retry on 400/401/403/409 (will not succeed on retry)
step(){
	local okMsg="$1" errMsg="$2" method="$3" url="$4" ctype="$5" body="$6" ok="$7" attempt=1
	while (( attempt <= 3 )); do
		api "$method" "$url" "$ctype" "$body"
		if [[ "$API_CODE" == "$ok" ]]; then
			echo "$okMsg"
			return 0
		fi
		## Already exists (Classic returns 409, Pro API returns 400 DUPLICATE_FIELD): skip, don't fail
		if [[ "$API_CODE" == "409" ]] || { [[ "$API_CODE" == "400" ]] && [[ "$API_BODY" == *DUPLICATE_FIELD* ]]; }; then
			echo "Already exists, skipping: ${okMsg% created}"
			return 0
		fi
		echo "$API_CODE"
		[[ -n "$API_BODY" ]] && echo "  Response: $(echo "$API_BODY" | tr -d '\n' | cut -c1-400)"
		case "$API_CODE" in 400|401|403|409) break;; esac
		(( attempt++ ))
		sleep 3
	done
	echo "$errMsg"
	return 1
}

XML="application/xml"
JSON="application/json"

## Gateway: find the working Classic path
if [[ "$authMode" == "gateway" ]]; then
	for candidate in "${GW_CLASSIC_CANDIDATES[@]}"; do
		GW_CLASSIC_PREFIX="$candidate"
		api GET "$(classicUrl categories)" "$XML"
		if [[ "$API_CODE" == "200" ]]; then
			echo "Classic API reachable via gateway at ${candidate}"
			break
		fi
		echo "Classic probe ${candidate}: HTTP ${API_CODE}"
		GW_CLASSIC_PREFIX=""
	done
	if [[ -z "$GW_CLASSIC_PREFIX" ]]; then
		echo "Could not reach the Classic API through the gateway; Classic steps will fail."
		echo "Check the integration's Classic privileges, or use the Jamf Pro API client option."
	fi
	echo
fi

###################################################################################################
# Check-in settings (Pro API v3): enable login/logout hooks + check for policies at login/logout
###################################################################################################

api GET "$(proUrl v3/check-in)" "$JSON"
if [[ "$API_CODE" == "200" ]]; then
	## PUT replaces the object, so send back the current settings with our two changes
	checkInBody=$( echo "$API_BODY" | jq -c '.createHooks = true | .hookPolicies = true' )
	step "Login hooks and check for policies at login enabled" \
		"Error enabling login hooks / check for policies at login" \
		PUT "$(proUrl v3/check-in)" "$JSON" "$checkInBody" 200
else
	echo "$API_CODE"
	echo "Error reading check-in settings"
fi

echo

###################################################################################################
# Category (Pro API v1)
###################################################################################################

step "Jamf Connect category created" "Error creating Jamf Connect category" \
	POST "$(proUrl v1/categories)" "$JSON" \
	'{"name":"Jamf Connect","priority":9}' 201

echo

###################################################################################################
# Mobile Accounts Extension Attribute (Classic)
###################################################################################################

eaBody=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<computer_extension_attribute>
	<id>0</id>
	<name>Mobile Accounts</name>
	<enabled>true</enabled>
	<description>Monitors mobile accounts on Macs</description>
	<data_type>String</data_type>
	<input_type>
		<platform>Mac</platform>
		<type>Script</type>
		<script>#!/bin/bash

NETACCLIST=$(dscl . list /Users OriginalNodeName | awk &apos;{print $1}&apos; 2&gt;/dev/null)
if [ &quot;$NETACCLIST&quot; == &quot;&quot; ]; then
	echo &quot;&lt;result&gt;No Mobile Accounts&lt;/result&gt;&quot;
else
	echo &quot;&lt;result&gt;$NETACCLIST&lt;/result&gt;&quot;
fi
exit 0</script>
	</input_type>
	<inventory_display>General</inventory_display>
	<recon_display>Extension Attributes</recon_display>
</computer_extension_attribute>
EOF
)
step "Extension Attribute created" "Error creating Extension Attribute" \
	POST "$(classicUrl computerextensionattributes/id/0)" "$XML" "$eaBody" 201

echo

###################################################################################################
# Scripts (Pro API v1 - script contents are plain text, no base64)
###################################################################################################

## createScript "Name" "file" [param4] [param5] [param6] [param7]
createScript(){
	local name="$1" file="$2" body
	body=$( jq -n -c \
		--arg name "$name" \
		--rawfile contents "$scriptPath/$file" \
		--arg p4 "${3:-}" --arg p5 "${4:-}" --arg p6 "${5:-}" --arg p7 "${6:-}" \
		'{name:$name, categoryName:"Jamf Connect", priority:"AFTER", info:"", notes:"",
		  parameter4:$p4, parameter5:$p5, parameter6:$p6, parameter7:$p7, scriptContents:$contents}
		 | with_entries(select(.value != ""))
		 | . + {info:"", notes:""}' )
	step "$name script created" "Error creating $name script" \
		POST "$(proUrl v1/scripts)" "$JSON" "$body" 201
	echo
}

createScript "Demobilize - Helper" "Demobilize - Helper.sh" "Title" "Message line 1" "Message line 2" "Icon path"
createScript "Demobilize - Trigger" "Demobilize - Trigger.sh" "Custom trigger (optional)"
createScript "Demobilize - Migrate" "Demobilize - Migrate.sh"

###################################################################################################
# Smart Computer Groups (Classic)
###################################################################################################

sg1=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<computer_group>
	<id>0</id>
	<name>Demobilize - No Mobile Accounts</name>
	<is_smart>true</is_smart>
	<site>
		<id>-1</id>
		<name>None</name>
	</site>
	<criteria>
		<criterion>
			<name>Mobile Accounts</name>
			<priority>0</priority>
			<and_or>and</and_or>
			<search_type>is</search_type>
			<value>No Mobile Accounts</value>
			<opening_paren>false</opening_paren>
			<closing_paren>false</closing_paren>
		</criterion>
	</criteria>
</computer_group>
EOF
)
step "Smart Group (Demobilize - No Mobile Accounts) created" \
	"Error creating Smart Group (Demobilize - No Mobile Accounts)" \
	POST "$(classicUrl computergroups/id/0)" "$XML" "$sg1" 201
echo

sg2=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<computer_group>
	<id>0</id>
	<name>Demobilize - Mobile Accounts</name>
	<is_smart>true</is_smart>
	<site>
		<id>-1</id>
		<name>None</name>
	</site>
	<criteria>
		<criterion>
			<name>Mobile Accounts</name>
			<priority>0</priority>
			<and_or>and</and_or>
			<search_type>is not</search_type>
			<value>No Mobile Accounts</value>
			<opening_paren>false</opening_paren>
			<closing_paren>false</closing_paren>
		</criterion>
		<criterion>
			<name>Mobile Accounts</name>
			<priority>0</priority>
			<and_or>and</and_or>
			<search_type>is not</search_type>
			<value></value>
			<opening_paren>false</opening_paren>
			<closing_paren>false</closing_paren>
		</criterion>
	</criteria>
</computer_group>
EOF
)
step "Smart Group (Demobilize - Mobile Accounts) created" \
	"Error creating Smart Group (Demobilize - Mobile Accounts)" \
	POST "$(classicUrl computergroups/id/0)" "$XML" "$sg2" 201
echo

sg3=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<computer_group>
	<id>0</id>
	<name>Demobilize - Jamf Connect not installed</name>
	<is_smart>true</is_smart>
	<site>
		<id>-1</id>
		<name>None</name>
	</site>
	<criteria>
		<criterion>
			<name>Application Title</name>
			<priority>0</priority>
			<and_or>and</and_or>
			<search_type>is not</search_type>
			<value>Jamf Connect.app</value>
			<opening_paren>false</opening_paren>
			<closing_paren>false</closing_paren>
		</criterion>
	</criteria>
</computer_group>
EOF
)
step "Smart Group (Demobilize - Jamf Connect not installed) created" \
	"Error creating Smart Group (Demobilize - Jamf Connect not installed)" \
	POST "$(classicUrl computergroups/id/0)" "$XML" "$sg3" 201
echo

sg4=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<computer_group>
	<id>0</id>
	<name>Demobilize - Jamf Connect installed</name>
	<is_smart>true</is_smart>
	<site>
		<id>-1</id>
		<name>None</name>
	</site>
	<criteria>
		<criterion>
			<name>Application Title</name>
			<priority>0</priority>
			<and_or>and</and_or>
			<search_type>is</search_type>
			<value>Jamf Connect.app</value>
			<opening_paren>false</opening_paren>
			<closing_paren>false</closing_paren>
		</criterion>
	</criteria>
</computer_group>
EOF
)
step "Smart Group (Demobilize - Jamf Connect installed) created" \
	"Error creating Smart Group (Demobilize - Jamf Connect installed)" \
	POST "$(classicUrl computergroups/id/0)" "$XML" "$sg4" 201
echo

###################################################################################################
# Jamf System Events PPPC configuration profile (Classic)
# Required to allow us to request users log out
###################################################################################################

pppc=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<os_x_configuration_profile>
<general>
	<id>0</id>
	<name>Demobilize - Jamf System Events PPPC</name>
	<description/>
	<site>
		<id>-1</id>
		<name>None</name>
	</site>
	<category>
		<name>Jamf Connect</name>
	</category>
	<distribution_method>Install Automatically</distribution_method>
	<user_removable>false</user_removable>
	<level>System</level>
	<uuid>75F225AE-83D5-4B93-A18D-7E4126B9C14E</uuid>
	<redeploy_on_update>Newly Assigned</redeploy_on_update>
	<payloads>&lt;?xml version="1.0" encoding="UTF-8"?&gt;&lt;!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"&gt;&lt;plist version="1"&gt;&lt;dict&gt;&lt;key&gt;PayloadUUID&lt;/key&gt;&lt;string&gt;75F225AE-83D5-4B93-A18D-7E4126B9C14E&lt;/string&gt;&lt;key&gt;PayloadType&lt;/key&gt;&lt;string&gt;Configuration&lt;/string&gt;&lt;key&gt;PayloadOrganization&lt;/key&gt;&lt;string&gt;Jamf&lt;/string&gt;&lt;key&gt;PayloadIdentifier&lt;/key&gt;&lt;string&gt;75F225AE-83D5-4B93-A18D-7E4126B9C14E&lt;/string&gt;&lt;key&gt;PayloadDisplayName&lt;/key&gt;&lt;string&gt;Demobilize - Jamf System Events PPPC&lt;/string&gt;&lt;key&gt;PayloadDescription&lt;/key&gt;&lt;string/&gt;&lt;key&gt;PayloadVersion&lt;/key&gt;&lt;integer&gt;1&lt;/integer&gt;&lt;key&gt;PayloadEnabled&lt;/key&gt;&lt;true/&gt;&lt;key&gt;PayloadRemovalDisallowed&lt;/key&gt;&lt;true/&gt;&lt;key&gt;PayloadScope&lt;/key&gt;&lt;string&gt;System&lt;/string&gt;&lt;key&gt;PayloadContent&lt;/key&gt;&lt;array&gt;&lt;dict&gt;&lt;key&gt;PayloadUUID&lt;/key&gt;&lt;string&gt;00C525C4-99A2-436D-897C-C02BE6374C60&lt;/string&gt;&lt;key&gt;PayloadType&lt;/key&gt;&lt;string&gt;com.apple.TCC.configuration-profile-policy&lt;/string&gt;&lt;key&gt;PayloadOrganization&lt;/key&gt;&lt;string&gt;Jamf&lt;/string&gt;&lt;key&gt;PayloadIdentifier&lt;/key&gt;&lt;string&gt;00C525C4-99A2-436D-897C-C02BE6374C60&lt;/string&gt;&lt;key&gt;PayloadDisplayName&lt;/key&gt;&lt;string&gt;Privacy Preferences Policy Control&lt;/string&gt;&lt;key&gt;PayloadDescription&lt;/key&gt;&lt;string/&gt;&lt;key&gt;PayloadVersion&lt;/key&gt;&lt;integer&gt;1&lt;/integer&gt;&lt;key&gt;PayloadEnabled&lt;/key&gt;&lt;true/&gt;&lt;key&gt;Services&lt;/key&gt;&lt;dict&gt;&lt;key&gt;AppleEvents&lt;/key&gt;&lt;array&gt;&lt;dict&gt;&lt;key&gt;Identifier&lt;/key&gt;&lt;string&gt;com.jamf.management.service&lt;/string&gt;&lt;key&gt;AEReceiverIdentifierType&lt;/key&gt;&lt;string&gt;bundleID&lt;/string&gt;&lt;key&gt;CodeRequirement&lt;/key&gt;&lt;string&gt;anchor apple generic and identifier "com.jamf.management.Jamf" and (certificate leaf[field.1.2.840.113635.100.6.1.9] /* exists */ or certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = "483DWKW443")&lt;/string&gt;&lt;key&gt;IdentifierType&lt;/key&gt;&lt;string&gt;bundleID&lt;/string&gt;&lt;key&gt;StaticCode&lt;/key&gt;&lt;integer&gt;0&lt;/integer&gt;&lt;key&gt;AEReceiverIdentifier&lt;/key&gt;&lt;string&gt;com.apple.systemevents&lt;/string&gt;&lt;key&gt;Allowed&lt;/key&gt;&lt;integer&gt;1&lt;/integer&gt;&lt;key&gt;AEReceiverCodeRequirement&lt;/key&gt;&lt;string&gt;identifier "com.apple.systemevents" and anchor apple&lt;/string&gt;&lt;/dict&gt;&lt;dict&gt;&lt;key&gt;Identifier&lt;/key&gt;&lt;string&gt;com.jamf.management.service&lt;/string&gt;&lt;key&gt;AEReceiverIdentifierType&lt;/key&gt;&lt;string&gt;bundleID&lt;/string&gt;&lt;key&gt;CodeRequirement&lt;/key&gt;&lt;string&gt;anchor apple generic and identifier "com.jamf.management.Jamf" and (certificate leaf[field.1.2.840.113635.100.6.1.9] /* exists */ or certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = "483DWKW443")&lt;/string&gt;&lt;key&gt;IdentifierType&lt;/key&gt;&lt;string&gt;bundleID&lt;/string&gt;&lt;key&gt;StaticCode&lt;/key&gt;&lt;integer&gt;0&lt;/integer&gt;&lt;key&gt;AEReceiverIdentifier&lt;/key&gt;&lt;string&gt;com.apple.systemuiserver&lt;/string&gt;&lt;key&gt;Allowed&lt;/key&gt;&lt;integer&gt;1&lt;/integer&gt;&lt;key&gt;AEReceiverCodeRequirement&lt;/key&gt;&lt;string&gt;identifier "com.apple.systemuiserver" and anchor apple&lt;/string&gt;&lt;/dict&gt;&lt;/array&gt;&lt;/dict&gt;&lt;/dict&gt;&lt;/array&gt;&lt;/dict&gt;&lt;/plist&gt;</payloads>
</general>
	<scope>
		<all_computers>false</all_computers>
	</scope>
</os_x_configuration_profile>
EOF
)
step "Demobilize - Jamf System Events PPPC configuration profile created" \
	"Error creating Demobilize - Jamf System Events PPPC configuration profile" \
	POST "$(classicUrl osxconfigurationprofiles/id/0)" "$XML" "$pppc" 201
echo

###################################################################################################
# Policies (Classic)
###################################################################################################

policy1=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<policy>
	<general>
		<name>Demobilize - Install Jamf Connect</name>
		<enabled>false</enabled>
		<trigger>USER_INITIATED</trigger>
		<frequency>Once per computer</frequency>
		<category>
			<name>Jamf Connect</name>
		</category>
	</general>
	<scope>
		<all_computers>false</all_computers>
		<computer_groups>
			<computer_group>
				<name>Demobilize - Jamf Connect not installed</name>
			</computer_group>
		</computer_groups>
		<exclusions>
			<computer_groups>
				<computer_group>
					<name>Demobilize - No Mobile Accounts</name>
				</computer_group>
			</computer_groups>
		</exclusions>
	</scope>
	<scripts>
		<size>1</size>
		<script>
			<name>Demobilize - Helper</name>
			<priority>After</priority>
		</script>
	</scripts>
	<files_processes>
		<kill_process>false</kill_process>
		<run_command>/usr/local/bin/authchanger -reset -preAuth JamfConnectLogin:DeMobilize,privileged</run_command>
	</files_processes>
	<maintenance>
		<recon>true</recon>
	</maintenance>
	<self_service>
		<use_for_self_service>true</use_for_self_service>
		<self_service_display_name>Jamf Connect</self_service_display_name>
		<install_button_text>Install</install_button_text>
		<self_service_description>*Jamf Connect* is a tool which helps keep your Mac password in sync with your other company passwords. The installation requires you to log out and back in again, please make sure that you have saved your work before proceeding.</self_service_description>
		<force_users_to_view_description>true</force_users_to_view_description>
		<feature_on_main_page>false</feature_on_main_page>
		<self_service_categories>
			<category>
				<name>Jamf Connect</name>
				<display_in>true</display_in>
				<feature_in>false</feature_in>
			</category>
		</self_service_categories>
	</self_service>
</policy>
EOF
)
step "Demobilize - Install Jamf Connect policy created" \
	"Error creating Demobilize - Install Jamf Connect policy" \
	POST "$(classicUrl policies/id/0)" "$XML" "$policy1" 201
echo

policy2=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<policy>
	<general>
		<name>Demobilize - Inventory update</name>
		<enabled>false</enabled>
		<trigger>EVENT</trigger>
		<trigger_login>true</trigger_login>
		<frequency>Ongoing</frequency>
		<category>
			<name>Jamf Connect</name>
		</category>
	</general>
	<scope>
		<all_computers>false</all_computers>
		<computer_groups>
			<computer_group>
				<name>Demobilize - Jamf Connect installed</name>
			</computer_group>
		</computer_groups>
		<exclusions>
			<computer_groups>
				<computer_group>
					<name>Demobilize - No Mobile Accounts</name>
				</computer_group>
			</computer_groups>
		</exclusions>
	</scope>
	<scripts>
		<size>1</size>
		<script>
			<name>Demobilize - Trigger</name>
			<priority>After</priority>
		</script>
	</scripts>
	<maintenance>
		<recon>true</recon>
	</maintenance>
</policy>
EOF
)
step "Demobilize - Inventory update policy created" \
	"Error creating Demobilize - Inventory update policy" \
	POST "$(classicUrl policies/id/0)" "$XML" "$policy2" 201
echo

## Policy 3, depends on the workflow chosen earlier
if [[ "$selection" == "1" ]]; then
	policy3=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<policy>
	<general>
		<name>Demobilize - Reset login window</name>
		<enabled>false</enabled>
		<trigger>EVENT</trigger>
		<trigger_other>demobilizeCustomTrigger</trigger_other>
		<frequency>Ongoing</frequency>
		<category>
			<name>Jamf Connect</name>
		</category>
	</general>
	<scope>
		<all_computers>true</all_computers>
	</scope>
	<files_processes>
		<kill_process>false</kill_process>
		<run_command>/usr/local/bin/authchanger -reset</run_command>
	</files_processes>
</policy>
EOF
)
	step "Demobilize - Reset login window policy created" \
		"Error creating Demobilize - Reset login window policy" \
		POST "$(classicUrl policies/id/0)" "$XML" "$policy3" 201
	lastPolicy="Demobilize - Reset login window"
else
	policy3=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<policy>
	<general>
		<name>Demobilize - Activate Jamf Connect Login</name>
		<enabled>false</enabled>
		<trigger>EVENT</trigger>
		<trigger_other>demobilizeCustomTrigger</trigger_other>
		<frequency>Ongoing</frequency>
		<category>
			<name>Jamf Connect</name>
		</category>
	</general>
	<scope>
		<all_computers>true</all_computers>
	</scope>
	<scripts>
		<size>1</size>
		<script>
			<name>Demobilize - Migrate</name>
			<priority>After</priority>
		</script>
	</scripts>
</policy>
EOF
)
	step "Demobilize - Activate Jamf Connect Login policy created" \
		"Error creating Demobilize - Activate Jamf Connect Login policy" \
		POST "$(classicUrl policies/id/0)" "$XML" "$policy3" 201
	lastPolicy="Demobilize - Activate Jamf Connect Login"
fi

echo
echo "-------------"
echo "**NOTE**"
echo
echo "Additional setup steps are required"
echo
echo 'Scope the configuration profile "Demobilize - Jamf System Events PPPC" to target the Smart Group "Demobilize - Jamf Connect installed"'
echo "Add JamfConnect.pkg to the policy Demobilize - Install Jamf Connect"
echo "Add JamfConnectLaunchAgent.pkg to the policy ${lastPolicy}"

echo
echo "-------------"
echo "Done!"
echo "Please review any errors and their associated HTTP status codes"
echo
echo "-------------"
echo "Common HTTP status codes"
echo "400 - Bad request"
echo "401 - Unauthorized (check your API credentials/privileges)"
echo "403 - Forbidden (API role is missing a required privilege)"
echo "409 - Conflict (check that the item does not already exist)"
