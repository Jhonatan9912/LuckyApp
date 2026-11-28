# backend/gunicorn.conf.py
import os

bind = f"0.0.0.0:{os.environ.get('PORT', '8080')}"  # Railway inyecta PORT
workers = int(os.environ.get('WEB_CONCURRENCY', '2'))
# Hilos por worker: una petición lenta (push, correo) no frena las reservas de los demás
threads = int(os.environ.get('GUNICORN_THREADS', '8'))
timeout = 120
loglevel = os.environ.get("LOG_LEVEL", "info")
