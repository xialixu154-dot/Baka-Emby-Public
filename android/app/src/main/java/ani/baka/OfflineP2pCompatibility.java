package ani.baka;

/** Device-specific Wi-Fi Direct prerequisites, not location access. */
public final class OfflineP2pCompatibility {
    private OfflineP2pCompatibility() {}
    public static boolean hostNeedsLocation(String manufacturer, String brand, int sdk) {
        // OnePlus/ColorOS device feedback: createGroup immediately failed
        // while system location was off. Require it before creating a group
        // on OnePlus, and keep other modern devices' existing guest behavior.
        return sdk < 33 || "oneplus".equalsIgnoreCase(manufacturer)
                || "oneplus".equalsIgnoreCase(brand);
    }
    public static String createFailure(boolean unsupported, boolean busy, boolean locationOn) {
        if (unsupported) return "unsupported";
        if (busy) return "busy";
        return locationOn ? "createFailed" : "createFailedLocationOff";
    }
}
