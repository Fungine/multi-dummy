package omg.funghi.dummy.web.app.controller;

import jakarta.servlet.http.HttpServletRequest;
import org.springframework.stereotype.Controller;
import org.springframework.ui.Model;
import org.springframework.web.bind.annotation.GetMapping;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Enumeration;
import java.util.LinkedHashMap;
import java.util.Map;

@Controller
public class HeaderCheckController {

    @GetMapping({"/", "/headers"})
    public String headers(HttpServletRequest request, Model model) {
        // Read specific headers (case-insensitive)
        String tenant = getHeaderIgnoreCase(request, "X-Tenant-Id");
        String user = getHeaderIgnoreCase(request, "X-User-Id");

        // Collect all headers into a LinkedHashMap to preserve order
        Map<String, String> headers = new LinkedHashMap<>();
        Enumeration<String> names = request.getHeaderNames();
        if (names != null) {
            while (names.hasMoreElements()) {
                String name = names.nextElement();
                headers.put(name, request.getHeader(name));
            }
        }

        String host = getHeaderIgnoreCase(request, "X-Forwarded-Host");
        if (host == null) host = request.getServerName();
        String keycloakLogout = "http://auth.localhost/realms/multitenant/protocol/openid-connect/logout"
                + "?client_id=oauth2-proxy"
                + "&post_logout_redirect_uri=" + URLEncoder.encode("http://" + host + "/headers", StandardCharsets.UTF_8);
        String logoutUrl = "/oauth2/sign_out?rd=" + URLEncoder.encode(keycloakLogout, StandardCharsets.UTF_8);

        model.addAttribute("tenant", tenant);
        model.addAttribute("user", user);
        model.addAttribute("headers", headers);
        model.addAttribute("logoutUrl", logoutUrl);

        return "headers";
    }

    private String getHeaderIgnoreCase(HttpServletRequest request, String headerName) {
        Enumeration<String> names = request.getHeaderNames();
        if (names == null) return null;
        while (names.hasMoreElements()) {
            String n = names.nextElement();
            if (n.equalsIgnoreCase(headerName)) {
                return request.getHeader(n);
            }
        }
        return null;
    }
}
