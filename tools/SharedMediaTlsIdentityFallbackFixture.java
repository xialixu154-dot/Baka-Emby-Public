package ani.baka;

import java.io.ByteArrayInputStream;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.util.Arrays;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

/** Inject only the unavailable primary provider; fallback remains real JCA. */
public final class SharedMediaTlsIdentityFallbackFixture {
    public static void main(String[] args) throws Exception {
        AtomicInteger primary = new AtomicInteger(), secondary = new AtomicInteger();
        Map<String, Object> out = SharedMediaTlsIdentity.generateWith(
                () -> { primary.incrementAndGet(); throw new IllegalStateException("fixture"); },
                () -> { secondary.incrementAndGet(); return SharedMediaTlsIdentity.generateRsa(); });
        try {
            X509Certificate cert = (X509Certificate) CertificateFactory.getInstance("X.509")
                    .generateCertificate(new ByteArrayInputStream((byte[]) out.get("certificateDer")));
            if (primary.get() != 1 || secondary.get() != 1 || !"RSA".equals(cert.getPublicKey().getAlgorithm()))
                throw new AssertionError("fallback must be real RSA exactly once");
            cert.verify(cert.getPublicKey());
            try {
                SharedMediaTlsIdentity.generateWith(
                        () -> {throw new IllegalArgumentException("secret fixture");},
                        () -> {throw new IllegalStateException("secret fixture");});
                throw new AssertionError("both failures must fail closed");
            } catch (SharedMediaTlsIdentity.IdentityFailure failure) {
                if (!"platformFailure".equals(failure.primary) || !"platformFailure".equals(failure.fallback)
                        || failure.getMessage().contains("secret")) throw new AssertionError("diagnostics not bounded");
            }
            System.out.println("PASS native fallback one real RSA attempt; both failures fail closed");
        } finally {
            Arrays.fill((byte[]) out.get("privateKeyPkcs8"), (byte) 0);
        }
    }
}
