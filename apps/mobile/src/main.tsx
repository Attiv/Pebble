import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { QueryClientProvider } from "@tanstack/react-query";
import { initializeProfileStorageNamespace, queryClient } from "@pebble/shared/lib";
import "../../../src/styles/index.css";
import "./styles/mobile.css";

async function bootstrap() {
  await initializeProfileStorageNamespace();
  await import("@pebble/shared/lib");
  const { default: App } = await import("./App");

  createRoot(document.getElementById("root")!).render(
    <StrictMode>
      <QueryClientProvider client={queryClient}>
        <App />
      </QueryClientProvider>
    </StrictMode>,
  );
}

void bootstrap();
