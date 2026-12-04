FROM python:3.11-slim

WORKDIR /app

# Install Noto CJK font for Chinese note rendering
RUN apt-get update \
    && apt-get install -y --no-install-recommends fonts-noto-cjk \
    && rm -rf /var/lib/apt/lists/*

COPY wechat_server/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

COPY wechat_server/app ./app
COPY assets/native_note ./assets/native_note

ENV NATIVE_NOTE_ASSETS_DIR=/app/assets/native_note
ENV DATABASE_PATH=/app/data/wechat_notes.db
ENV PYTHONUNBUFFERED=1

EXPOSE 8000

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
