FROM python:3.13-slim-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends ghostscript && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
USER nobody
CMD exec gunicorn -b 0.0.0.0:${PORT:-8090} -w 2 -t 120 app:app
