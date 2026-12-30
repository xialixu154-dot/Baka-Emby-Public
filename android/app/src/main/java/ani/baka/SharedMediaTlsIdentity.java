package ani.baka;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.SecureRandom;
import java.security.Signature;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.PKCS8EncodedKeySpec;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.TimeZone;

/**
 * Generates one ephemeral, locally signed EC or RSA TLS server identity using platform
 * JCA primitives. No hidden Android APIs, native code, third-party dependency
 * or persistent key material are required. The Dart client pins the exact
 * certificate SHA-256 DER fingerprint from the out-of-band pairing.
 */
public final class SharedMediaTlsIdentity {
    private SharedMediaTlsIdentity() {}

    public static final class IdentityFailure extends Exception {
        public final String primary;
        public final String fallback;
        IdentityFailure(String primary, String fallback) {
            super("Temporary identity generation failed");
            this.primary = primary;
            this.fallback = fallback;
        }
    }

    private static final class StageFailure extends Exception {
        final String stage;
        StageFailure(String stage) { this.stage = stage; }
    }

    @FunctionalInterface
    interface IdentityAttempt { Map<String, Object> run() throws Exception; }

    // A failed platform EC provider must not prevent local sharing. RSA uses
    // the same certificate pinning and TLS security; never fall back to HTTP.
    static Map<String, Object> generateWith(IdentityAttempt primary, IdentityAttempt fallback)
            throws IdentityFailure {
        String first;
        try { return primary.run(); }
        catch (Exception e) { first = stage(e); }
        try { return fallback.run(); }
        catch (Exception e) { throw new IdentityFailure(first, stage(e)); }
    }

    private static String stage(Exception e) {
        return e instanceof StageFailure ? ((StageFailure) e).stage : "platformFailure";
    }

    public static Map<String, Object> generate() throws IdentityFailure {
        return generateWith(() -> generateAlgorithm(false), () -> generateAlgorithm(true));
    }

    // Explicit second attempt when Dart's TLS parser rejects a platform EC
    // identity. Both branches always generate a fresh in-memory private key.
    public static Map<String, Object> generateRsa() throws IdentityFailure {
        try { return generateAlgorithm(true); }
        catch (Exception e) { throw new IdentityFailure("notAttempted", stage(e)); }
    }

    private static Map<String, Object> generateAlgorithm(boolean rsa) throws Exception {
        SecureRandom random = new SecureRandom();
        KeyPair keys;
        String keyAlgorithm = rsa ? "RSA" : "EC";
        String signatureAlgorithm = rsa ? "SHA256withRSA" : "SHA256withECDSA";
        try {
            KeyPairGenerator generator = KeyPairGenerator.getInstance(keyAlgorithm);
            if (rsa) generator.initialize(2048, random);
            else generator.initialize(new ECGenParameterSpec("secp256r1"), random);
            keys = generator.generateKeyPair();
        } catch (Exception failure) { throw new StageFailure("keyGeneration"); }

        byte[] publicDer, privateDer = null;
        PrivateKey exported;
        try {
            publicDer = keys.getPublic().getEncoded();
            privateDer = keys.getPrivate().getEncoded();
            if (publicDer == null || publicDer.length == 0 ||
                    privateDer == null || privateDer.length == 0) {
                throw new IllegalStateException("non-exportable temporary key");
            }
            exported = KeyFactory.getInstance(keyAlgorithm)
                    .generatePrivate(new PKCS8EncodedKeySpec(privateDer));
        } catch (Exception failure) {
            if (privateDer != null) java.util.Arrays.fill(privateDer, (byte) 0);
            throw new StageFailure("keyEncoding");
        }
        byte[] serialBytes = new byte[16];
        random.nextBytes(serialBytes);
        BigInteger serial = new BigInteger(1, serialBytes);
        if (serial.signum() == 0) serial = BigInteger.ONE;

        // RFC 5758 ECDSA params absent; SHA256withRSA params explicit NULL.
        byte[] algorithm = rsa
                ? sequence(oid(new byte[]{0x2a, (byte) 0x86, 0x48,
                        (byte) 0x86, (byte) 0xf7, 0x0d, 0x01, 0x01, 0x0b}), tlv(0x05, new byte[0]))
                : sequence(oid(new byte[]{0x2a, (byte) 0x86, 0x48,
                        (byte) 0xce, 0x3d, 0x04, 0x03, 0x02}));
        byte[] name = sequence(tlv(0x31, sequence(
                oid(new byte[]{0x55, 0x04, 0x03}),
                tlv(0x0c, "Baka Local Media".getBytes(StandardCharsets.UTF_8)))));
        long now = System.currentTimeMillis();
        byte[] validity = sequence(time(now - 10L * 60L * 1000L),
                time(now + 24L * 60L * 60L * 1000L));

        // End-entity BasicConstraints; digitalSignature; TLS server auth EKU.
        byte[] basicConstraints = sequence(oid(new byte[]{0x55, 0x1d, 0x13}),
                tlv(0x01, new byte[]{(byte) 0xff}), tlv(0x04, sequence()));
        byte[] keyUsage = sequence(oid(new byte[]{0x55, 0x1d, 0x0f}),
                tlv(0x01, new byte[]{(byte) 0xff}),
                tlv(0x04, tlv(0x03, new byte[]{0x07, (byte) 0x80})));
        byte[] eku = sequence(oid(new byte[]{0x55, 0x1d, 0x25}),
                tlv(0x04, sequence(oid(new byte[]{0x2b, 0x06, 0x01, 0x05,
                        0x05, 0x07, 0x03, 0x01}))));
        byte[] tbs = sequence(tlv(0xa0, integer(BigInteger.valueOf(2))),
                integer(serial), algorithm, name, validity, name,
                publicDer,
                tlv(0xa3, sequence(basicConstraints, keyUsage, eku)));

        try {
            byte[] signature;
            try {
                Signature signer = Signature.getInstance(signatureAlgorithm);
                // Sign with the exported key, not a provider-only key handle.
                signer.initSign(exported, random);
                signer.update(tbs);
                signature = signer.sign();
            } catch (Exception failure) { throw new StageFailure("signature"); }
            byte[] certificate = sequence(tbs, algorithm,
                    tlv(0x03, concat(new byte[]{0}, signature)));

            X509Certificate cert;
            try {
                cert = (X509Certificate) CertificateFactory.getInstance("X.509")
                        .generateCertificate(new ByteArrayInputStream(certificate));
            } catch (Exception failure) { throw new StageFailure("certificateParse"); }
            try {
                cert.checkValidity();
                cert.verify(keys.getPublic());
                if (cert.getBasicConstraints() != -1 ||
                        !MessageDigest.isEqual(publicDer, cert.getPublicKey().getEncoded()))
                    throw new IllegalStateException("invalid certificate");
            } catch (Exception failure) { throw new StageFailure("certificateVerify"); }
            Map<String, Object> result = new HashMap<>();
            result.put("certificateDer", cert.getEncoded());
            result.put("privateKeyPkcs8", privateDer);
            result.put("algorithm", keyAlgorithm);
            return result;
        } catch (Exception failure) {
            java.util.Arrays.fill(privateDer, (byte) 0);
            throw failure;
        }
    }

    private static byte[] time(long millis) {
        Date date = new Date(millis);
        SimpleDateFormat year = new SimpleDateFormat("yyyy", Locale.US);
        year.setTimeZone(TimeZone.getTimeZone("UTC"));
        int value = Integer.parseInt(year.format(date));
        boolean utc = value >= 1950 && value < 2050;
        SimpleDateFormat format = new SimpleDateFormat(utc ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'", Locale.US);
        format.setTimeZone(TimeZone.getTimeZone("UTC"));
        return tlv(utc ? 0x17 : 0x18, format.format(date).getBytes(StandardCharsets.US_ASCII));
    }

    private static byte[] integer(BigInteger value) { return tlv(0x02, value.toByteArray()); }
    private static byte[] oid(byte[] value) { return tlv(0x06, value); }
    private static byte[] sequence(byte[]... parts) { return tlv(0x30, concat(parts)); }
    private static byte[] concat(byte[]... parts) {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        for (byte[] part : parts) output.write(part, 0, part.length);
        return output.toByteArray();
    }
    /** DER definite length using the minimal length encoding. */
    private static byte[] tlv(int tag, byte[] value) {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        output.write(tag);
        int length = value.length;
        if (length < 128) output.write(length);
        else {
            int octets = 0, remainder = length;
            while (remainder != 0) { octets++; remainder >>>= 8; }
            output.write(0x80 | octets);
            for (int i = octets - 1; i >= 0; i--) output.write((length >>> (8 * i)) & 0xff);
        }
        output.write(value, 0, value.length);
        return output.toByteArray();
    }
}
