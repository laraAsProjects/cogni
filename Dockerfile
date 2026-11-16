# Container image for the cogni web UI (server.py). Used for hosting;
# for local use, the Quick start in README.md is simpler.
FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY core.py server.py ./
COPY static ./static

# Keep the lookup cache on a volume (see docker-compose in the hosting setup),
# so it survives rebuilds.
ENV COGNI_CACHE_PATH=/data/cache.json
RUN mkdir -p /data && useradd --create-home cogni && chown cogni /data
USER cogni

EXPOSE 8000
CMD ["uvicorn", "server:app", "--host", "0.0.0.0", "--port", "8000"]
