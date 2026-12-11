package com.clouddeploy;

import com.clouddeploy.security.JwtTokenProvider;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import tools.jackson.databind.ObjectMapper;

import java.util.List;

import static org.hamcrest.Matchers.containsString;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.options;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.patch;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@TestPropertySource(properties = {
        "spring.datasource.url=jdbc:h2:mem:integrationdb;MODE=PostgreSQL;DATABASE_TO_LOWER=TRUE;DEFAULT_NULL_ORDERING=HIGH;DB_CLOSE_DELAY=-1",
        "spring.flyway.enabled=true",
        "spring.jpa.hibernate.ddl-auto=validate"
})
class CloudDeployApplicationIntegrationTest {

    @Autowired
    private MockMvc mockMvc;

    @Autowired
    private ObjectMapper objectMapper;

    @Autowired
    private Flyway flyway;

    @Autowired
    private JwtTokenProvider jwtTokenProvider;

    @Test
    @DisplayName("Flyway should execute all SQL migrations cleanly against schema")
    void testFlywayMigrationsApplied() {
        assertNotNull(flyway);
        assertEquals(3, flyway.info().applied().length, "Expected V1, V2, and V3 Flyway migrations to be applied");
    }

    @Test
    @DisplayName("Actuator health and prometheus histogram metrics work internally while /actuator/env is restricted")
    void testActuatorSecurityAndPrometheusHistograms() throws Exception {
        // Generate an HTTP request so http.server.requests histogram buckets are populated
        mockMvc.perform(get("/actuator/health"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("UP"));

        // Verify Prometheus endpoint exposes histogram buckets with le and uri labels for p95 panel
        MvcResult promResult = mockMvc.perform(get("/actuator/prometheus"))
                .andExpect(status().isOk())
                .andReturn();
        String promBody = promResult.getResponse().getContentAsString();
        assertTrueContains(promBody, "http_server_requests_seconds_bucket{");
        assertTrueContains(promBody, "le=\"");
        assertTrueContains(promBody, "uri=\"");

        // Verify restricted actuator paths are denied without authentication (401)
        mockMvc.perform(get("/actuator/env"))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.status").value(401))
                .andExpect(jsonPath("$.error").value("Unauthorized"))
                .andExpect(jsonPath("$.validationErrors").doesNotExist());
    }

    @Test
    @DisplayName("CORS should permit explicitly configured origins and reject untrusted wildcard origins")
    void testCorsOriginRestrictions() throws Exception {
        // Allowed localhost origin from application-test.yml
        mockMvc.perform(options("/api/v1/auth/login")
                        .header("Origin", "http://localhost:3000")
                        .header("Access-Control-Request-Method", "POST"))
                .andExpect(status().isOk())
                .andExpect(header().string("Access-Control-Allow-Origin", "http://localhost:3000"))
                .andExpect(header().string("Access-Control-Allow-Credentials", "true"));

        // Untrusted origin must be rejected without Access-Control-Allow-Origin
        mockMvc.perform(options("/api/v1/auth/login")
                        .header("Origin", "https://evil.example.com")
                        .header("Access-Control-Request-Method", "POST"))
                .andExpect(status().isForbidden())
                .andExpect(header().doesNotExist("Access-Control-Allow-Origin"));
    }

    @Test
    @DisplayName("Full Auth (Register/Login consistent JWT roles) + Task CRUD + Role & User Isolation lifecycle")
    void testFullAuthenticatedLifecycle() throws Exception {
        // 1. Register user A
        String registerPayload = """
                {
                  "username": "alice_sb4",
                  "email": "alice_sb4@example.com",
                  "password": "StrongPassword123!"
                }
                """;

        MvcResult regResult = mockMvc.perform(post("/api/v1/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(registerPayload))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.token").isNotEmpty())
                .andExpect(jsonPath("$.username").value("alice_sb4"))
                .andReturn();

        String regToken = objectMapper.readTree(regResult.getResponse().getContentAsString())
                .get("token").asString();
        assertFalse(regToken.isBlank());
        assertEquals(List.of("ROLE_USER"), jwtTokenProvider.getRolesFromJwt(regToken));

        // 2. Login user A and verify identical JWT role claims between register() and login()
        String loginPayload = """
                {
                  "usernameOrEmail": "alice_sb4",
                  "password": "StrongPassword123!"
                }
                """;

        MvcResult loginResult = mockMvc.perform(post("/api/v1/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(loginPayload))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.token").isNotEmpty())
                .andReturn();

        String aliceToken = objectMapper.readTree(loginResult.getResponse().getContentAsString())
                .get("token").asString();
        assertEquals(jwtTokenProvider.getRolesFromJwt(regToken), jwtTokenProvider.getRolesFromJwt(aliceToken));
        assertEquals(jwtTokenProvider.getUserIdFromJwt(regToken), jwtTokenProvider.getUserIdFromJwt(aliceToken));

        // Verify ROLE_USER cannot access ADMIN-restricted actuator endpoints
        mockMvc.perform(get("/actuator/env")
                        .header("Authorization", "Bearer " + aliceToken))
                .andExpect(status().isForbidden());

        // 3. Create task as user A (using registration token to verify it works immediately)
        String taskPayload = """
                {
                  "title": "Verify Spring Boot 4.2.0",
                  "description": "End-to-end REST + JWT + Flyway test",
                  "status": "TODO",
                  "priority": "HIGH"
                }
                """;

        MvcResult createResult = mockMvc.perform(post("/api/v1/tasks")
                        .header("Authorization", "Bearer " + regToken)
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(taskPayload))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.title").value("Verify Spring Boot 4.2.0"))
                .andExpect(jsonPath("$.status").value("TODO"))
                .andReturn();

        long taskId = objectMapper.readTree(createResult.getResponse().getContentAsString())
                .get("id").asLong();

        // 4. List tasks as user A
        mockMvc.perform(get("/api/v1/tasks")
                        .header("Authorization", "Bearer " + aliceToken))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.content[0].id").value(taskId));

        // 5. Update task status
        mockMvc.perform(patch("/api/v1/tasks/{id}/status", taskId)
                        .header("Authorization", "Bearer " + aliceToken)
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"status\":\"COMPLETED\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("COMPLETED"));

        // 6. Register user B and verify user B cannot access user A's task
        String userBPayload = """
                {
                  "username": "bob_sb4",
                  "email": "bob_sb4@example.com",
                  "password": "StrongPassword123!"
                }
                """;
        MvcResult bobReg = mockMvc.perform(post("/api/v1/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(userBPayload))
                .andExpect(status().isCreated())
                .andReturn();
        String bobToken = objectMapper.readTree(bobReg.getResponse().getContentAsString())
                .get("token").asString();

        mockMvc.perform(get("/api/v1/tasks/{id}", taskId)
                        .header("Authorization", "Bearer " + bobToken))
                .andExpect(status().isNotFound());

        // 7. Delete task as user A
        mockMvc.perform(delete("/api/v1/tasks/{id}", taskId)
                        .header("Authorization", "Bearer " + aliceToken))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));
    }

    private void assertTrueContains(String content, String expectedSubstring) {
        org.hamcrest.MatcherAssert.assertThat(content, containsString(expectedSubstring));
    }
}
