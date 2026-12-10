export interface ServerLaunchRequest {
  readonly argv: string[];
  readonly exeDir: string;
  readonly cwd: string;
  readonly homeDir: string;
  readonly currentPath: string;
  readonly envLibnode: string;
  readonly envServerEntry: string;
  readonly envWebDist: string;
  readonly envDptyBin: string;
}

export type ServerLaunchAction =
  | "print_version"
  | "self_test"
  | "launch"
  | "node_passthrough"
  | "error";

export interface ServerLaunchPlan {
  readonly ok: boolean;
  readonly action: ServerLaunchAction;
  readonly version: string;
  readonly error: string;
  readonly augmentedPath: string;
  readonly libnodeCandidates: string[];
  readonly serverEntryCandidates: string[];
  readonly webDistCandidates: string[];
  readonly dptyCandidates: string[];
  readonly fallbackCwd: string;
  readonly needsChdir: boolean;
}

export type ServerCoreMsg =
  | { readonly kind: "prepare_launch"; readonly request: ServerLaunchRequest }
  | { readonly kind: "self_test" };

export interface ServerVersionInfo {
  readonly appName: string;
  readonly version: string;
  readonly runtime: string;
}
