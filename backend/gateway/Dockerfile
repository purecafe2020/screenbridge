FROM python:3.12-slim

# yt-dlp 是网关的通用提取引擎（Unlicense）；版本只设下限，
# 平台接口变化快，部署者可用 docker compose build --no-cache 升级到最新。
RUN pip install --no-cache-dir "yt-dlp>=2025.1.1"

WORKDIR /app
COPY gateway.py /app/gateway.py

ENV GATEWAY_PORT=8080
EXPOSE 8080
CMD ["python3", "/app/gateway.py"]
