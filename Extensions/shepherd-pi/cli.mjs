import { runCLI } from './main.mjs';

try {
  process.exitCode = await runCLI(process.argv.slice(2));
} catch (error) {
  console.error(`Shepherd Pi: ${error.message}`);
  process.exitCode = 1;
}
