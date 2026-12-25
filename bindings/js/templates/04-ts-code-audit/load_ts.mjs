import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";

const require = createRequire(import.meta.url);

/**
 * Resolves the `typescript` compiler API from standard Node module paths
 * (`node_modules` / `NODE_PATH`), falling back to `LATTICELOG_NPM_TOOLS_DIR`
 * when running repo checks without committing `node_modules`.
 */
export function loadTypeScript() {
  try {
    return require("typescript");
  } catch {
    const dirs = [
      process.env.LATTICELOG_NPM_TOOLS_DIR,
      path.join(os.tmpdir(), "latticelog-npm-tools"),
    ].filter(Boolean);
    for (const dir of dirs) {
      try {
        return require(path.join(dir, "node_modules", "typescript"));
      } catch {
        // continue
      }
    }
    throw new Error(
      "Template 04 requires `typescript` (install via `npm install --save-dev typescript`).",
    );
  }
}
