import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { App } from "./App";
import { ErrorBoundary } from "./ErrorBoundary";
import { keepFocus } from "./focus";
import { startPreferences } from "./preferences";
import "./global.css";

const root = document.getElementById("root");
if (!root) throw new Error("Root element not found");

startPreferences();
keepFocus();
createRoot(root).render(
  <StrictMode>
    <ErrorBoundary>
      <App />
    </ErrorBoundary>
  </StrictMode>,
);
