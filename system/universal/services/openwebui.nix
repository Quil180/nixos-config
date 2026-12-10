_: {
  flake.nixosModules.openwebui = _: {
    services.open-webui = {
      enable = true;
      port = 3000;
      environment = {
        # Localhost-only UI: skip login screen
        WEBUI_AUTH = "False";
        # Ollama backend (default port 11434)
        OLLAMA_BASE_URL = "http://localhost:11434";
        # OpenAI-compatible backend (strata / llama.cpp runs on port 8080)
        OPENAI_API_BASE_URL = "http://localhost:8080/v1";
      };
    };
  };
}
