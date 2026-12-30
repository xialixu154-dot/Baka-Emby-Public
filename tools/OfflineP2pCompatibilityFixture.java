import ani.baka.OfflineP2pCompatibility;
public final class OfflineP2pCompatibilityFixture {
    static void check(boolean ok) { if (!ok) throw new AssertionError("Wi-Fi compatibility policy"); }
    public static void main(String[] args) {
        check(OfflineP2pCompatibility.hostNeedsLocation("OnePlus","oneplus",36));
        check(OfflineP2pCompatibility.hostNeedsLocation("OPPO","ONEPLUS",35));
        check(!OfflineP2pCompatibility.hostNeedsLocation("Samsung","samsung",36));
        check(OfflineP2pCompatibility.hostNeedsLocation("Samsung","samsung",32));
        check("busy".equals(OfflineP2pCompatibility.createFailure(false,true,false)));
        check("unsupported".equals(OfflineP2pCompatibility.createFailure(true,false,false)));
        check("createFailedLocationOff".equals(OfflineP2pCompatibility.createFailure(false,false,false)));
        check("createFailed".equals(OfflineP2pCompatibility.createFailure(false,false,true)));
        System.out.println("PASS native OnePlus and legacy location gates plus exact failure mapping");
    }
}
