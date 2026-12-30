from pathlib import Path
import re
root=Path(".sdk-reference/Clients/Java/src/main/java/EmbyClient/api")
views=(root/"UserViewsServiceApi.java").read_text()
users=(root/"UserServiceApi.java").read_text()
details=(root/"UserLibraryServiceApi.java").read_text()
items=(root/"ItemsServiceApi.java").read_text()
dto=(root.parent/"model/BaseItemDto.java").read_text()
contract=Path("lib/emby/emby_sdk_contract.dart").read_text()
assert '"/Users/{UserId}/Views"' in views
assert '"IncludeExternalContent", includeExternalContent' in views
assert "includeExternalContent == null" in views
assert '"/Users/AuthenticateByName"' in users
assert "'IncludeExternalContent': 'false'" in contract
assert "['Users', userId, 'Views']" in contract
assert "['Users', 'AuthenticateByName']" in contract
assert '"/Users/{UserId}/Items/{Id}"' in details
assert "getUsersByUseridItemsById" in details
assert "Options: Budget, Chapters, DateCreated, Genres" in items
assert 'ProviderIds' in items
assert '@SerializedName("Genres")' in dto
assert '@SerializedName("ProductionYear")' in dto
assert '@SerializedName("ProductionLocations")' in dto
assert re.search(r"\[\s*'Users',\s*userId,\s*'Items',\s*id,?\s*\]", contract)
assert "'ProviderIds,Genres'" in contract
print("Official pinned SDK request contract matches Baka endpoints and required view parameter")
