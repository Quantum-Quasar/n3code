import { CustomModelSetting, TrimmedString, makeProviderSettingsSchema } from "@t3tools/contracts";
import * as Effect from "effect/Effect";
import * as Schema from "effect/Schema";

export const AcpRegistryDistributionPreference = Schema.Literals(["auto", "binary", "npx", "uvx"]);
export type AcpRegistryDistributionPreference = typeof AcpRegistryDistributionPreference.Type;

export interface AcpModelNameTransform {
  readonly modelNamePattern: string;
  readonly modelNameReplacement: string;
}

export function compileAcpModelNameRegex(pattern: string): RegExp | null {
  const trimmed = pattern.trim();
  if (trimmed.length === 0) return null;
  try {
    const literalMatch = /^\/(.+)\/([dgimsuvy]*)$/.exec(trimmed);
    if (literalMatch !== null) {
      return new RegExp(literalMatch[1]!, literalMatch[2]!);
    }
    return new RegExp(trimmed, "g");
  } catch {
    return null;
  }
}

export function formatAcpModelName(name: string, transform?: AcpModelNameTransform): string {
  if (transform === undefined) return name;
  const regex = compileAcpModelNameRegex(transform.modelNamePattern);
  if (regex === null) return name;
  try {
    const replaced = name.replace(regex, transform.modelNameReplacement).trim();
    return replaced.length > 0 ? replaced : name;
  } catch {
    return name;
  }
}

const ValidOptionalRegexString = TrimmedString.check(
  Schema.makeFilter(
    (value: string) => value.length === 0 || compileAcpModelNameRegex(value) !== null,
    { message: "Must be a valid JavaScript regular expression." },
  ),
);

export const AcpRegistrySettings = makeProviderSettingsSchema(
  {
    source: Schema.Literals(["registry", "local"]).pipe(
      Schema.withDecodingDefault(Effect.succeed("registry")),
      Schema.annotateKey({
        title: "ACP source",
        providerSettingsForm: {
          control: "select",
          options: [
            { value: "registry", label: "ACP Registry" },
            { value: "local", label: "Local command" },
          ],
        },
      }),
    ),
    enabled: Schema.Boolean.pipe(
      Schema.withDecodingDefault(Effect.succeed(true)),
      Schema.annotateKey({ providerSettingsForm: { hidden: true } }),
    ),
    agentId: TrimmedString.pipe(
      Schema.withDecodingDefault(Effect.succeed("")),
      Schema.annotateKey({
        title: "Registry agent ID",
        description: "Agent identifier from the official ACP Registry, for example 'devin'.",
        providerSettingsForm: { placeholder: "devin", clearWhenEmpty: "persist" },
      }),
    ),
    commandPath: TrimmedString.pipe(
      Schema.withDecodingDefault(Effect.succeed("")),
      Schema.annotateKey({
        title: "Executable override",
        description:
          "Executable on this environment. For registry agents, this overrides the distribution executable while keeping its arguments and environment.",
        providerSettingsForm: { placeholder: "Registry default", clearWhenEmpty: "omit" },
      }),
    ),
    commandArgs: Schema.Array(Schema.String).pipe(
      Schema.withDecodingDefault(Effect.succeed([])),
      Schema.annotateKey({ providerSettingsForm: { hidden: true } }),
    ),
    authMethodId: TrimmedString.pipe(
      Schema.withDecodingDefault(Effect.succeed("")),
      Schema.annotateKey({
        title: "Authentication method",
        description:
          "Optional ACP authentication method ID. By default, the first agent-managed method is selected.",
        providerSettingsForm: { placeholder: "auto", clearWhenEmpty: "omit" },
      }),
    ),
    modelNamePattern: ValidOptionalRegexString.pipe(
      Schema.withDecodingDefault(Effect.succeed("")),
      Schema.annotateKey({
        title: "Model name regex",
        description:
          "Optional regex matched against discovered model names to rewrite them in the UI (model IDs stay unchanged). Supports plain patterns or /pattern/flags.",
        providerSettingsForm: {
          placeholder: "e.g. ^Fireworks:\\s*accounts/fireworks/models/",
          clearWhenEmpty: "omit",
        },
      }),
    ),
    modelNameReplacement: Schema.String.pipe(
      Schema.withDecodingDefault(Effect.succeed("")),
      Schema.annotateKey({
        title: "Model name replacement",
        description:
          "Replacement text for matches of Model name regex (supports $1, $2 capture groups). Leave empty to strip matched text.",
        providerSettingsForm: {
          placeholder: "Leave empty to strip",
          clearWhenEmpty: "omit",
        },
      }),
    ),
    distribution: AcpRegistryDistributionPreference.pipe(
      Schema.withDecodingDefault(Effect.succeed("auto")),
      Schema.annotateKey({ providerSettingsForm: { hidden: true } }),
    ),
    customModels: Schema.Array(CustomModelSetting).pipe(
      Schema.withDecodingDefault(Effect.succeed([])),
      Schema.annotateKey({ providerSettingsForm: { hidden: true } }),
    ),
  },
  {
    order: [
      "source",
      "agentId",
      "commandPath",
      "authMethodId",
      "modelNamePattern",
      "modelNameReplacement",
    ],
  },
);
export type AcpRegistrySettings = typeof AcpRegistrySettings.Type;
