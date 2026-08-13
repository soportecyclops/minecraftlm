"""
Ollama service - reuses the OpenAI Responses API client, pointed at a local
Ollama server instead of api.openai.com.
"""
import openai

from app.agent.llms.base import ThinkingLevel
from app.agent.llms.oai import OpenAIService
from app.config import settings


class OllamaService(OpenAIService):
    """Service for interacting with a local Ollama server via its
    OpenAI-compatible Responses API (Ollama >= 0.13.3)."""

    def __init__(self, model_id: str, thinking_level: ThinkingLevel = "med"):
        real_model_id = model_id.removeprefix("ollama/")
        super(OpenAIService, self).__init__(real_model_id, thinking_level)
        self.client = openai.AsyncOpenAI(
            base_url=settings.ollama_base_url,
            api_key="ollama",
        )
