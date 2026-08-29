import { afterEach, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";

const TIMEOUT = 30_000;

const ZAI_ENV_KEYS = ["ZAI_API_KEY", "ZHIPU_API_KEY", "FX_ZAI_API_KEY"] as const;

let home: string | null = null;

afterEach(() => {
  if (home) rmSync(home, { recursive: true, force: true });
  home = null;
});

function newTestHome(): string {
  home = mkdtempSync(join(tmpdir(), "fx-provider-zai-"));
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  return home;
}

type FxEnv = Record<string, string | undefined>;

function baseEnv(testHome: string, extraEnv: FxEnv): FxEnv {
  const env: FxEnv = {
    HOME: testHome,
    FX_AUTO_UPGRADE: "0",
    FX_SKIP_ONBOARDING: "1",
    NO_COLOR: "1",
  };
  for (const key of ZAI_ENV_KEYS) env[key] = undefined;
  for (const [key, value] of Object.entries(extraEnv)) {
    env[key] = value;
  }
  return env;
}

function runFxCli(testHome: string, args: string[], extraEnv: FxEnv = {}) {
  return runFx(args, { cwd: testHome, env: baseEnv(testHome, extraEnv) });
}

function writeSeededZaiAuth(testHome: string, apiKey: string): void {
  const fxDir = join(testHome, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  const authPath = join(fxDir, "zai-auth.json");
  writeFileSync(authPath, JSON.stringify({ api_key: apiKey }) + "\n", {
    mode: 0o600,
  });
  chmodSync(authPath, 0o600);
}

function startFakeZaiServer(expectedAuth: string, responseText: string) {
  let requestCount = 0;
  let lastAuth: string | null = null;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      const path = new URL(request.url).pathname;
      if (path !== "/v1/chat/completions") {
        return new Response("not found\n", { status: 404 });
      }
      requestCount += 1;
      lastAuth = request.headers.get("authorization");
      const chunk = (content: string | null) =>
        `data: ${JSON.stringify({
          id: "chatcmpl-zai-e2e",
          object: "chat.completion.chunk",
          created: 1,
          model: "glm-5.3",
          choices: [
            {
              index: 0,
              delta: content ? { content } : {},
              finish_reason: content ? null : "stop",
            },
          ],
        })}\n\n`;
      const usage = `data: ${JSON.stringify({
        id: "chatcmpl-zai-e2e",
        object: "chat.completion.chunk",
        created: 1,
        model: "glm-5.3",
        choices: [],
        usage: { prompt_tokens: 3, completion_tokens: 2, total_tokens: 5 },
      })}\n\n`;
      const payload =
        chunk(responseText) + chunk(null) + usage + "data: [DONE]\n\n";
      return new Response(payload, {
        status: lastAuth === expectedAuth ? 200 : 401,
        headers: { "content-type": "text/event-stream" },
      });
    },
  });
  return {
    get requestCount() {
      return requestCount;
    },
    get lastAuth() {
      return lastAuth;
    },
    url: `http://127.0.0.1:${server.port}/v1/chat/completions`,
    stop() {
      server.stop(true);
    },
  };
}

test(
  "fx login zai explains the API key flow without starting an OAuth flow",
  async () => {
    const testHome = newTestHome();
    const result = await runFxCli(testHome, ["login", "zai"]);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("Z.ai uses an API key or Coding Plan token");
    expect(result.stderr).toContain("ZAI_API_KEY");
    expect(result.stderr).toContain("zai-auth.json");
  },
  TIMEOUT,
);

test(
  "fx provider zai fails without a credential and succeeds with an env key",
  async () => {
    const testHome = newTestHome();

    const missing = await runFxCli(testHome, ["provider", "zai"]);
    expect(missing.code).toBe(1);
    expect(missing.stderr).toContain("Z.ai credential is unavailable");

    const activated = await runFxCli(testHome, ["provider", "zai"], {
      ZAI_API_KEY: "env-zai-key",
    });
    expect(activated.code).toBe(0);
    expect(activated.stdout).toContain("Provider set to Z.ai.");

    const settings = JSON.parse(
      readFileSync(join(testHome, ".fx", "settings.json"), "utf8"),
    );
    expect(settings.provider).toBe("zai");
    expect(settings.models.zai).toBe("glm-5.3");
  },
  TIMEOUT,
);

test(
  "fx models lists the Z.ai catalog once the provider is selected",
  async () => {
    const testHome = newTestHome();
    const activated = await runFxCli(testHome, ["provider", "zai"], {
      ZAI_API_KEY: "env-zai-key",
    });
    expect(activated.code).toBe(0);

    const result = await runFxCli(testHome, ["models"]);
    expect(result.code).toBe(0);
    for (const model of ["glm-5.3", "glm-5.3-flash", "glm-5.2", "glm-5", "glm-4.7", "glm-4-plus", "codegeex-4"]) {
      expect(result.stdout).toContain(model);
    }
    expect(result.stdout).toContain("Z.ai subscription");
  },
  TIMEOUT,
);

test(
  "fx ask streams from the Z.ai OpenAI-compatible endpoint with the env key",
  async () => {
    const testHome = newTestHome();
    const activated = await runFxCli(testHome, ["provider", "zai"], {
      ZAI_API_KEY: "env-zai-key",
    });
    expect(activated.code).toBe(0);

    const fake = startFakeZaiServer("Bearer env-zai-key", "ZAI_E2E_OK");
    try {
      const result = await runFxCli(testHome, ["ask", "say hi"], {
        ZAI_API_KEY: "env-zai-key",
        FX_E2E_ZAI_STREAM_URL: fake.url,
      });
      if (result.code !== 0) {
        console.error("ask env-key failed", {
          code: result.code,
          stdout: result.stdout,
          stderr: result.stderr,
          fakeUrl: fake.url,
        });
      }
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("ZAI_E2E_OK");
      expect(fake.requestCount).toBe(1);
      expect(fake.lastAuth).toBe("Bearer env-zai-key");
    } finally {
      fake.stop();
    }
  },
  TIMEOUT,
);

test(
  "fx ask uses the stored zai-auth.json credential when no env key is set",
  async () => {
    const testHome = newTestHome();
    writeSeededZaiAuth(testHome, "stored-zai-key");
    const activated = await runFxCli(testHome, ["provider", "zai"]);
    expect(activated.code).toBe(0);

    const fake = startFakeZaiServer("Bearer stored-zai-key", "ZAI_E2E_STORED_OK");
    try {
      const result = await runFxCli(testHome, ["ask", "say hi"], {
        FX_E2E_ZAI_STREAM_URL: fake.url,
      });
      if (result.code !== 0) {
        console.error("ask stored-key failed", {
          code: result.code,
          stdout: result.stdout,
          stderr: result.stderr,
          fakeUrl: fake.url,
        });
      }
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("ZAI_E2E_STORED_OK");
      expect(fake.lastAuth).toBe("Bearer stored-zai-key");
    } finally {
      fake.stop();
    }
  },
  TIMEOUT,
);

test(
  "fx logout zai removes only the Z.ai credential file",
  async () => {
    const testHome = newTestHome();
    writeSeededZaiAuth(testHome, "stored-zai-key");

    const result = await runFxCli(testHome, ["logout", "zai"]);
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("Signed out of Z.ai.");
    expect(existsSync(join(testHome, ".fx", "zai-auth.json"))).toBe(false);

    const repeat = await runFxCli(testHome, ["logout", "zai"]);
    expect(repeat.code).toBe(0);
    expect(repeat.stdout).toContain("No Z.ai login session found.");
  },
  TIMEOUT,
);

test(
  "provider aliases zhipu, z-ai, and glm resolve to the Z.ai provider",
  async () => {
    const aliasHome = mkdtempSync(join(tmpdir(), "fx-provider-zai-alias-"));
    try {
      mkdirSync(join(aliasHome, ".fx"), { recursive: true, mode: 0o700 });
      for (const alias of ["zhipu", "z-ai", "glm"]) {
        const activated = await runFxCli(aliasHome, ["provider", alias], {
          ZAI_API_KEY: "alias-zai-key",
        });
        expect(activated.code).toBe(0);
        expect(
          activated.stdout.includes("Provider set to Z.ai.") ||
            activated.stdout.includes("Z.ai is already selected."),
          ).toBe(true);
      }
      const settings = JSON.parse(
        readFileSync(join(aliasHome, ".fx", "settings.json"), "utf8"),
      );
      expect(settings.provider).toBe("zai");
    } finally {
      rmSync(aliasHome, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);
