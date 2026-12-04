FROM python:3.11-slim

WORKDIR /app

# Install fontconfig + CJK fonts so Pillow always renders crisp Chinese text
RUN apt-get update \
    && apt-get install -y --no-install-recommends fontconfig fonts-wqy-zenhei fonts-noto-cjk \
    && fc-cache -fv \
    && rm -rf /var/lib/apt/lists/*

COPY wechat_server/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

COPY wechat_server/app ./app
COPY assets/native_note ./assets/native_note

# Fail fast at image build time if no Chinese-capable font is detected
RUN python -c "from app.renderer import require_cjk_font; print('Verified CJK font:', require_cjk_font())"

ENV NATIVE_NOTE_ASSETS_DIR=/app/assets/native_note
ENV DATABASE_PATH=/app/data/wechat_notes.db
ENV PYTHONUNBUFFERED=1

EXPOSE 8000

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
