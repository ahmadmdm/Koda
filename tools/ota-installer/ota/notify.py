"""Optional Telegram notifications to the owner (TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID)."""
from __future__ import annotations

import logging
import threading

import httpx

log = logging.getLogger("ota.notify")


def telegram(settings, text: str) -> None:
    if not (settings.telegram_bot_token and settings.telegram_chat_id):
        return

    def send():
        try:
            httpx.post(f"https://api.telegram.org/bot{settings.telegram_bot_token}/sendMessage",
                       json={"chat_id": settings.telegram_chat_id, "text": text,
                             "disable_web_page_preview": True}, timeout=15)
        except Exception as e:  # never let a notification break a request
            log.warning("telegram notification failed: %s", type(e).__name__)

    threading.Thread(target=send, daemon=True).start()
