// MtlsHandshake.java: one mutual-TLS handshake over loopback between two service
// identities that scripts/gen-keystores.sh made (hugmesh-generator#1177).
//
//   java MtlsHandshake.java <truststore.jks> <tspass> <server.jks> <serverpass> \
//        <client.jks|-> <clientpass|->
//
// The server needs a client certificate. With "-" for the client keystore the
// client offers none, and the handshake must fail. Prints one line:
//   OK <protocol> <cipher suite> server=<key alg> client=<key alg>
// or FAIL <exception> and exits 1.
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.security.KeyStore;
import java.security.cert.X509Certificate;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLServerSocket;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManagerFactory;

public class MtlsHandshake {
    static KeyStore load(String path, String pass) throws Exception {
        KeyStore ks = KeyStore.getInstance("JKS");
        try (InputStream in = new FileInputStream(path)) { ks.load(in, pass.toCharArray()); }
        return ks;
    }

    static SSLContext context(String tsPath, String tsPass, String ksPath, String ksPass) throws Exception {
        TrustManagerFactory tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        tmf.init(load(tsPath, tsPass));
        KeyManagerFactory kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        if (ksPath.equals("-")) {
            KeyStore empty = KeyStore.getInstance("JKS");
            empty.load(null, null);
            kmf.init(empty, new char[0]);
        } else {
            kmf.init(load(ksPath, ksPass), ksPass.toCharArray());
        }
        SSLContext ctx = SSLContext.getInstance("TLSv1.3");
        ctx.init(kmf.getKeyManagers(), tmf.getTrustManagers(), null);
        return ctx;
    }

    public static void main(String[] a) throws Exception {
        SSLContext server = context(a[0], a[1], a[2], a[3]);
        SSLContext client = context(a[0], a[1], a[4], a[5]);
        try (SSLServerSocket ss = (SSLServerSocket) server.getServerSocketFactory().createServerSocket(0)) {
            ss.setNeedClientAuth(true);
            ss.setEnabledProtocols(new String[] {"TLSv1.3"});
            CompletableFuture<String> srv = CompletableFuture.supplyAsync(() -> {
                try (SSLSocket s = (SSLSocket) ss.accept()) {
                    s.startHandshake();
                    X509Certificate peer = (X509Certificate) s.getSession().getPeerCertificates()[0];
                    OutputStream out = s.getOutputStream();
                    out.write(1);
                    out.flush();
                    return peer.getPublicKey().getAlgorithm();
                } catch (Exception e) {
                    return "ERR " + e;
                }
            });
            try (SSLSocket c = (SSLSocket) client.getSocketFactory().createSocket("127.0.0.1", ss.getLocalPort())) {
                c.setEnabledProtocols(new String[] {"TLSv1.3"});
                c.startHandshake();
                int b = c.getInputStream().read();
                X509Certificate srvCert = (X509Certificate) c.getSession().getPeerCertificates()[0];
                String clientAlg = srv.get(20, TimeUnit.SECONDS);
                if (b != 1 || clientAlg.startsWith("ERR")) {
                    System.out.println("FAIL server side: " + clientAlg);
                    System.exit(1);
                }
                System.out.println("OK " + c.getSession().getProtocol() + " " + c.getSession().getCipherSuite()
                        + " server=" + srvCert.getPublicKey().getAlgorithm() + " client=" + clientAlg);
            } catch (Exception e) {
                System.out.println("FAIL " + e);
                System.exit(1);
            }
        }
    }
}
