/// Request contract derived from the official Emby.ApiClients Java SDK,
/// revision f8499bd9d0e356b8a204a27b142765494dc6f450.
/// Retain the app's audited Dart HTTPS transport rather than bundling the
/// SDK's legacy OkHttp 2.x runtime. CI checks the pinned source contract.
abstract final class EmbySdkContract {
  static List<String> itemDetails(String userId, String id) => [
    'Users',
    userId,
    'Items',
    id,
  ];
  static const homeCatalogFields = 'ProviderIds,Genres';
  static const authenticateByName = ['Users', 'AuthenticateByName'];
  static List<String> userViews(String userId) => ['Users', userId, 'Views'];
  // The generated SDK declares IncludeExternalContent required. The app
  // only browses account-authorized local views; no external channels.
  static const viewsQuery = {'IncludeExternalContent': 'false'};
}
