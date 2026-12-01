# lan-llm-gateway
Wrap any OpenAI-compatible model backend running locally into a stable LAN endpoint with a fixed port and fixed API key. Auto-detects LM Studio / llama-server; also supports manual setup for Ollama, lms server, and others. Follows backend restarts automatically and passes SSE streams through unchanged.
