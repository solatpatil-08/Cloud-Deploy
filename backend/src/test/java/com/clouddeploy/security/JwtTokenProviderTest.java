package com.clouddeploy.security;

import com.clouddeploy.model.Role;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.authority.SimpleGrantedAuthority;

import java.util.Collections;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;

class JwtTokenProviderTest {

    private JwtTokenProvider jwtTokenProvider;
    private final String secret = "test-only-hs256-jwt-signing-key-never-use-in-prod-64chars-0001";
    private final long expirationMs = 3600000; // 1 hour

    @BeforeEach
    void setUp() {
        jwtTokenProvider = new JwtTokenProvider(secret, expirationMs);
    }

    @Test
    @DisplayName("Should generate valid JWT token with roles claim from Authentication")
    void testGenerateTokenFromAuthentication() {
        UserPrincipal userPrincipal = new UserPrincipal(
                1L, "devops_user", "devops@example.com", "password",
                Collections.singletonList(new SimpleGrantedAuthority("ROLE_USER"))
        );
        Authentication authentication = new UsernamePasswordAuthenticationToken(userPrincipal, null, userPrincipal.getAuthorities());

        String token = jwtTokenProvider.generateToken(authentication);

        assertNotNull(token);
        assertTrue(jwtTokenProvider.validateToken(token));
        assertEquals("devops_user", jwtTokenProvider.getUsernameFromJwt(token));
        assertEquals(1L, jwtTokenProvider.getUserIdFromJwt(token));
        assertEquals(List.of("ROLE_USER"), jwtTokenProvider.getRolesFromJwt(token));
    }

    @Test
    @DisplayName("Should generate valid JWT token with consistent roles claim from registration params")
    void testGenerateTokenFromParams() {
        String token = jwtTokenProvider.generateTokenFromUsername("admin_user", 2L, "admin@example.com", Role.ROLE_ADMIN);

        assertNotNull(token);
        assertTrue(jwtTokenProvider.validateToken(token));
        assertEquals("admin_user", jwtTokenProvider.getUsernameFromJwt(token));
        assertEquals(2L, jwtTokenProvider.getUserIdFromJwt(token));
        assertEquals(List.of("ROLE_ADMIN"), jwtTokenProvider.getRolesFromJwt(token));
    }

    @Test
    @DisplayName("Registration token and login token should produce identical claim structure for same user")
    void testRegistrationAndLoginTokenConsistency() {
        UserPrincipal principal = new UserPrincipal(
                5L, "consistent_user", "consistent@example.com", "encoded",
                Collections.singletonList(new SimpleGrantedAuthority("ROLE_USER"))
        );
        Authentication auth = new UsernamePasswordAuthenticationToken(principal, null, principal.getAuthorities());

        String loginToken = jwtTokenProvider.generateToken(auth);
        String registerToken = jwtTokenProvider.generateTokenFromUsername("consistent_user", 5L, "consistent@example.com", Role.ROLE_USER);

        assertEquals(jwtTokenProvider.getUsernameFromJwt(loginToken), jwtTokenProvider.getUsernameFromJwt(registerToken));
        assertEquals(jwtTokenProvider.getUserIdFromJwt(loginToken), jwtTokenProvider.getUserIdFromJwt(registerToken));
        assertEquals(jwtTokenProvider.getRolesFromJwt(loginToken), jwtTokenProvider.getRolesFromJwt(registerToken));
    }

    @Test
    @DisplayName("Should reject invalid or malformed JWT token")
    void testValidateTokenWithMalformedString() {
        String invalidToken = "not.a.valid.jwt.token";

        boolean isValid = jwtTokenProvider.validateToken(invalidToken);

        assertFalse(isValid);
    }

    @Test
    @DisplayName("Should reject expired token")
    void testValidateExpiredToken() {
        JwtTokenProvider shortLivedProvider = new JwtTokenProvider(secret, 1);
        String token = shortLivedProvider.generateTokenFromUsername("expired_user", 3L, "expired@example.com");

        try {
            Thread.sleep(15);
        } catch (InterruptedException ignored) {}

        boolean isValid = shortLivedProvider.validateToken(token);
        assertFalse(isValid);
    }
}
