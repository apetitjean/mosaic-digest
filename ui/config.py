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

APP_VERSION = "1.8.1"
# Maximum length of the user description (characters): enforced by the page AND by the server
PROFILE_DESCRIPTION_MAX = 4000
# Newsletter highlights: default and bounds (the generation script applies the same default)
HIGHLIGHTS_DEFAULT = 3
HIGHLIGHTS_MIN = 1
HIGHLIGHTS_MAX = 5
# Items per scoring call and new attempts of each pass (issue #50): default, minimum, maximum. Same values as
# Import-LlmSetting in lib/Mosaic.Llm.ps1 (a test checks it). Batch size 0 = the whole list in one call.
LLM_CALL_LIMITS = {
    "SCORING_BATCH_SIZE": (40, 10, 200),
    "SCORING_RETRIES": (1, 0, 3),
    "SUMMARY_RETRIES": (2, 0, 3),
    "HIGHLIGHTS_RETRIES": (1, 0, 3),
}
# Points added to every score (SCORE_OFFSET, Settings > Advanced settings): default, minimum, maximum; the value
# suggested when the fast mode of the scoring is turned on (a model without reasoning is stricter)
SCORE_OFFSET_LIMITS = (0, -5, 5)
SCORE_OFFSET_FAST = 2
# Instance settings (.env at the root of the Mosaic folder): read through settings_store.py
ENV_FILE    = DATA_DIR / ".env"

# Settings renamed to English (issue #19), old name -> new name. Same tables as lib/Mosaic.Config.ps1
# (tests/unit/ConfigMigration.Tests.ps1 checks it). The worker rewrites the files at startup
# (tools/Update-MosaicConfig.ps1); until then, and until Mosaic 2.0, an old name is still read.
CONFIG_SCHEMA = 2
RENAMED_ENV_KEYS = {
    "OLLAMA_MODEL_RESUMES": "OLLAMA_MODEL_SUMMARIES",
    "OLLAMA_NUM_CTX_RESUMES": "OLLAMA_NUM_CTX_SUMMARIES",
    "OLLAMA_THINK_RESUMES": "OLLAMA_THINK_SUMMARIES",
    "DEFAULT_RESUMES_PROVIDER": "DEFAULT_SUMMARIES_PROVIDER",
    "RESUME_BATCH_SIZE": "SUMMARY_BATCH_SIZE",
}
RENAMED_PROFILE_KEYS = {
    "a_retenir_max": "highlights_max",
    "think_resumes": "think_summaries",
    "or_resumes_model": "or_summaries_model",
    "model_resumes": "model_summaries",
}
# Keys of each entry of compare_variants (profile.json)
RENAMED_VARIANT_KEYS = {
    "resumes_provider": "summaries_provider",
    "resumes_model": "summaries_model",
}


def rename_profile_keys(profile: dict) -> list:
    """Renames the old keys of a profile in place (compare_variants included); the new key wins when both
    are set. Returns "old → new" for each one found."""
    done = []
    def rename(obj: dict, table: dict, prefix: str = "") -> None:
        if not any(k in obj for k in table):
            return
        items = list(obj.items())
        obj.clear()
        keys = {k for k, _ in items}
        for k, v in items:
            if k in table:
                done.append(f"{prefix}{k} → {table[k]}")
                if table[k] in keys:
                    continue
                k = table[k]
            obj[k] = v
    if isinstance(profile, dict):
        rename(profile, RENAMED_PROFILE_KEYS)
        for variant in profile.get("compare_variants") or []:
            if isinstance(variant, dict):
                rename(variant, RENAMED_VARIANT_KEYS, "compare_variants: ")
    return done
