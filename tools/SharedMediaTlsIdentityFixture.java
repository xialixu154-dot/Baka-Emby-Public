import ani.baka.SharedMediaTlsIdentity;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;

/** Host-side regression bridge, never bundled into Android. */
public final class SharedMediaTlsIdentityFixture {
    public static void main(String[] args) throws Exception {
        Map<String,Object> data = args.length > 2 && "rsa".equals(args[2])
                ? SharedMediaTlsIdentity.generateRsa() : SharedMediaTlsIdentity.generate();
        Files.write(Path.of(args[0]), (byte[]) data.get("certificateDer"));
        Files.write(Path.of(args[1]), (byte[]) data.get("privateKeyPkcs8"));
    }
}
