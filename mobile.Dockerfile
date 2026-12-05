FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends fonts-wqy-zenhei && rm -rf /var/lib/apt/lists/*
WORKDIR /srv
COPY wechat_server/mobile-requirements.txt .
RUN pip install --no-cache-dir -r mobile-requirements.txt
COPY assets/native_note/ assets/native_note/
COPY wechat_server/app/__init__.py wechat_server/app/mobile.py wechat_server/app/zhongyu.py wechat_server/app/renderer.py wechat_server/app/
COPY uniapp/dist/build/h5/ uniapp/dist/build/h5/
USER 65534:65534
EXPOSE 8000
CMD ["python","-m","uvicorn","app.mobile:app","--app-dir","wechat_server","--host","0.0.0.0","--port","8000","--workers","1","--no-access-log","--limit-concurrency","32"]
