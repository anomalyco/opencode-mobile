package ai.opencode.server.live

import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.model.OpenCodeAccount
import ai.opencode.server.model.OpenCodeIntegration.Method
import ai.opencode.server.model.OpenCodeMCPServer
import ai.opencode.server.retry.RequestIdempotency
import ai.opencode.server.testing.WireFixture
import ai.opencode.server.testing.WireFixture.Reply
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

class ServerDetailsTests {
    @get:Rule val isolation = TestIsolationRule()

    @Test
    fun decodesEveryMCPStatus() {
        val json = """
        {"location":{"directory":"/Users/kit"},"data":[
          {"name":"a","status":{"status":"connected"}},
          {"name":"b","status":{"status":"pending"}},
          {"name":"c","status":{"status":"disabled"}},
          {"name":"d","status":{"status":"failed","error":"exited"}},
          {"name":"e","status":{"status":"needs_auth","error":"Sign in"},"integrationID":"linear"},
          {"name":"f","status":{"status":"later"}}
        ]}
        """.trimIndent()
        val payload = decodedAs<LocatedPayload<List<MCPServerPayload>>>(json.toByteArray())
        assertEquals("/Users/kit", payload.location?.directory)
        assertEquals(
            listOf(
                OpenCodeMCPServer.Status.Connected, OpenCodeMCPServer.Status.Pending, OpenCodeMCPServer.Status.Disabled,
                OpenCodeMCPServer.Status.Failed("exited"), OpenCodeMCPServer.Status.NeedsAuth("Sign in"),
                OpenCodeMCPServer.Status.Unknown("later"),
            ),
            payload.data.map { it.server().status },
        )
        assertEquals("linear", payload.data[4].server().integrationID)
    }

    @Test
    fun decodesCredentialAndEnvironmentAccounts() {
        val json = """
        {"location":{"directory":"/Users/kit"},"data":[
          {"id":"opencode","name":"OpenCode Console","methods":[],"connections":[
            {"type":"credential","id":"cred_1","label":"Anomaly","method":"oauth"}]},
          {"id":"openai","name":"OpenAI","methods":[],"connections":[
            {"type":"credential","id":"cred_2","label":"default","method":"oauth"},
            {"type":"env","name":"OPENAI_API_KEY"}]},
          {"id":"linear","name":"Linear","methods":[],"connections":[]}
        ]}
        """.trimIndent()
        val payload = decodedAs<LocatedPayload<List<IntegrationPayload>>>(json.toByteArray())
        val accounts = payload.data.flatMap { it.accounts() }
        assertEquals(listOf("OpenCode Console", "OpenAI", "OpenAI"), accounts.map { it.provider })
        assertEquals(
            listOf(OpenCodeAccount.Method.OAuth, OpenCodeAccount.Method.OAuth, OpenCodeAccount.Method.Environment),
            accounts.map { it.method },
        )
        assertEquals(listOf("Anomaly", "default", "OPENAI_API_KEY"), accounts.map { it.label })
    }

    @Test
    fun decodesIntegrationsMethodsAndFiltersMCP() = runTest {
        val json = """
        {"location":{"directory":"/Users/kit"},"data":[
          {"id":"opencode","name":"OpenCode Console","methods":[
            {"type":"key","label":"API key (service account)"},
            {"type":"env","names":["OPENCODE_API_KEY"]},
            {"id":"device","type":"oauth","label":"OpenCode Console account","form":[
              {"key":"server","hidden":true,"type":"string","default":"https://opencode.ai/console"}
            ]}
          ],"connections":[]},
          {"id":"github-copilot","name":"GitHub Copilot","methods":[
            {"id":"device","type":"oauth","label":"Login with GitHub Copilot","form":[
              {"key":"deploymentType","required":true,"type":"string"}
            ]}
          ],"connections":[]},
          {"id":"bedrock","name":"Amazon Bedrock","methods":[
            {"type":"key","label":"Bedrock API key"},
            {"id":"aws-profile","type":"external","label":"AWS profile"}
          ],"connections":[]},
          {"id":"cli-only","name":"CLI Provider","methods":[
            {"id":"run","type":"command","label":"Run login","command":["cli","login"]}
          ],"connections":[]},
          {"id":"linear","name":"Linear","metadata":{"source":"mcp"},"methods":[
            {"id":"oauth","type":"oauth","label":"Sign in"}
          ],"connections":[]}
        ]}
        """.trimIndent()
        val fixture = WireFixture { Reply.Json(200, json) }
        val integrations = try { requestIntegrations(fixture.server) } finally { fixture.close() }
        assertEquals("GET /api/integration", fixture.requests.single().route)
        val byID = integrations.associateBy { it.id }
        assertEquals(listOf("Amazon Bedrock", "CLI Provider", "GitHub Copilot", "OpenCode Console"), integrations.map { it.name })

        // A hidden field keeps its default, so the sign-in still works here; sign-ins come before keys.
        assertEquals(
            listOf(Method.OAuth(id = "device", label = "OpenCode Console account"), Method.Key(label = "API key (service account)")),
            byID["opencode"]?.methods,
        )
        assertEquals(true, byID["opencode"]?.connectsHere)

        // A required visible field needs an answer the app can't give.
        assertEquals(listOf<Method>(Method.ComputerOnly(label = "Login with GitHub Copilot")), byID["github-copilot"]?.methods)
        assertEquals(false, byID["github-copilot"]?.connectsHere)

        assertEquals(listOf(Method.Key(label = "Bedrock API key"), Method.ComputerOnly(label = "AWS profile")), byID["bedrock"]?.methods)
        assertEquals(true, byID["bedrock"]?.connectsHere)
        assertEquals(listOf<Method>(Method.ComputerOnly(label = "Run login")), byID["cli-only"]?.methods)
        assertEquals(false, byID["cli-only"]?.connectsHere)
    }

    @Test
    fun onlyMCPConnectIsRetriedWhenUnsent() {
        assertEquals(RequestIdempotency.Unsafe, mcpConnectionIdempotency(connected = true))
        assertEquals(RequestIdempotency.Idempotent, mcpConnectionIdempotency(connected = false))
    }
}
