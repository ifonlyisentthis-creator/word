import { copyFileSync, cpSync, mkdirSync } from "node:fs";

const output = "build/afterword-public";
mkdirSync(output, { recursive: true });
for (const directory of ["web", "viewer", "admin"]) {
  cpSync(directory, output + "/" + directory, { recursive: true });
}
copyFileSync("automation/node_modules/@supabase/supabase-js/dist/umd/supabase.js",
             output + "/admin/supabase.js");
