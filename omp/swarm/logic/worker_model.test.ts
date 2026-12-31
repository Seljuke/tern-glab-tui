import { describe, expect, test } from "bun:test";
import {
	isSafeSwarmWorkerModel,
	modelIdentityForCompare,
	modelsMatchIgnoringThinking,
	WORKER_MODEL_FALLBACK_MSG,
} from "./worker_model";

describe("isSafeSwarmWorkerModel", () => {
	test("accepts provider/id and further slashes and colons", () => {
		expect(isSafeSwarmWorkerModel("openai/gpt-4o")).toBe(true);
		expect(isSafeSwarmWorkerModel("openrouter/meta/llama:free")).toBe(true);
		expect(isSafeSwarmWorkerModel("xai/grok-2:beta")).toBe(true);
	});
	test("refuses empty leading dash whitespace controls", () => {
		expect(isSafeSwarmWorkerModel("")).toBe(false);
		expect(isSafeSwarmWorkerModel(null)).toBe(false);
		expect(isSafeSwarmWorkerModel("-sneaky")).toBe(false);
		expect(isSafeSwarmWorkerModel("a b")).toBe(false);
		expect(isSafeSwarmWorkerModel("a\tb")).toBe(false);
		expect(isSafeSwarmWorkerModel("a\nb")).toBe(false);
		expect(isSafeSwarmWorkerModel("a\0b")).toBe(false);
	});
});

describe("modelsMatchIgnoringThinking", () => {
	test("same base different thinking level match", () => {
		expect(modelsMatchIgnoringThinking("openai/gpt-4o", "openai/gpt-4o:high")).toBe(
			true,
		);
		expect(modelsMatchIgnoringThinking("openai/gpt-4o:low", "openai/gpt-4o:high")).toBe(
			true,
		);
	});
	test("ignores persistent after an id containing colons", () => {
		expect(modelsMatchIgnoringThinking("provider/worker:beta:persistent", "provider/worker:beta:max")).toBe(true);
		expect(modelsMatchIgnoringThinking("provider/worker:beta:persistent", "provider/worker:max")).toBe(false);
	});
	test("different models do not match", () => {
		expect(modelsMatchIgnoringThinking("openai/a", "openai/b")).toBe(false);
	});
	test("colon inside id without thinking token kept", () => {
		expect(modelIdentityForCompare("openrouter/meta/llama:free")).toBe(
			"openrouter/meta/llama:free",
		);
	});
});

describe("WORKER_MODEL_FALLBACK_MSG", () => {
	test("exact user-visible wording", () => {
		expect(WORKER_MODEL_FALLBACK_MSG("a/b", "c/d")).toBe(
			"Worker model a/b could not be used. The agents run on c/d.",
		);
	});
});
