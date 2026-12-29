from pathlib import Path
root=Path(".sdk-reference/Clients/Java/src/main/java/EmbyClient/api")
views=(root/"UserViewsServiceApi.java").read_text()
users=(root/"UserServiceApi.java").read_text()
contract=Path("lib/emby/emby_sdk_contract.dart").read_text()
assert '"/Users/{UserId}/Views"' in views
assert '"IncludeExternalContent", includeExternalContent' in views
assert "includeExternalContent == null" in views
assert '"/Users/AuthenticateByName"' in users
assert "'IncludeExternalContent': 'false'" in contract
assert "['Users', userId, 'Views']" in contract
assert "['Users', 'AuthenticateByName']" in contract
print("Official pinned SDK request contract matches Baka endpoints and required view parameter")
