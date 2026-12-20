import os
from pathlib import Path

# Mosaic folder inside the container (MOSAIC_DATA_DIR lets the tests point elsewhere)
DATA_DIR             = Path(os.environ.get("MOSAIC_DATA_DIR", "/data"))
FEEDS_FILE           = DATA_DIR / "feeds.json"
USERS_DIR            = DATA_DIR / "users"
# Prompt templates, one set per language: prompts/<lang>/<file>. English is the fallback.
PROMPTS_DIR          = DATA_DIR / "prompts"
PROMPT_FILES         = {"scoring": "scoring.txt", "summaries": "summaries.txt", "highlights": "highlights.txt", "digest": "digest.txt"}
GIT_DIR              = DATA_DIR
# Newsletter languages offered in the UI. Any language the LLM can write works: languages without
# their own strings (i18n/) and prompts (prompts/) use the English ones and ask the LLM for that language.
LANGUAGES = {
    "en": "English",
    "fr": "Français",
    "de": "Deutsch",
    "es": "Español",
    "it": "Italiano",
    "pt": "Português",
    "nl": "Nederlands",
    "ru": "Русский",
    "zh": "中文",
}

# Names of other languages a source (feed) may be written in, for the language lists of the Feeds and
# reader pages (issue #11). Codes are ISO 639-1, as the generator reads them.
OTHER_SOURCE_LANGUAGES = {
    "ar": "العربية", "ca": "Català", "cs": "Čeština", "da": "Dansk", "el": "Ελληνικά", "fi": "Suomi",
    "he": "עברית", "hi": "हिन्दी", "hu": "Magyar", "ja": "日本語", "ko": "한국어", "no": "Norsk",
    "pl": "Polski", "ro": "Română", "sv": "Svenska", "tr": "Türkçe", "uk": "Українська",
}

APP_VERSION = "1.2.0"
# Maximum length of the user description (characters): enforced by the page AND by the server
PROFILE_DESCRIPTION_MAX = 4000
# Newsletter highlights: default and bounds (the generation script applies the same default)
A_RETENIR_DEFAULT = 3
A_RETENIR_MIN = 1
A_RETENIR_MAX = 5
# Instance settings (.env at the root of the Mosaic folder): read through settings_store.py
ENV_FILE    = DATA_DIR / ".env"
