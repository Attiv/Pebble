/// <reference types="vitest/config" />
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import path from "path";

const host = process.env.TAURI_DEV_HOST;

export default defineConfig({
  plugins: [react(), tailwindcss()],
  root: __dirname,
  clearScreen: false,
  resolve: {
    alias: {
      "@": path.resolve(__dirname, "../../src"),
      "@mobile": path.resolve(__dirname, "./src"),
      "@pebble/shared": path.resolve(__dirname, "../../packages/shared/src"),
    },
  },
  server: {
    port: 1422,
    strictPort: true,
    host: host || "127.0.0.1",
    hmr: host ? { protocol: "ws", host, port: 1423 } : undefined,
    fs: {
      allow: [path.resolve(__dirname, "../..")],
    },
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
  },
  test: {
    environment: "jsdom",
    globals: true,
  },
});
