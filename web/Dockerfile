FROM python:3.13-slim
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
RUN pip install --no-cache-dir paramiko==5.1.0
WORKDIR /app
COPY server.py management.py ./
COPY static/ ./static/
USER 65534:65534
CMD ["python", "server.py"]
