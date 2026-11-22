# The build cache test's app: a slow layer that stands in for installing
# dependencies, then the app's code, which the test changes between runs.
FROM python:3.12-slim
RUN date +%s%N >/built-at && sleep 60
WORKDIR /srv
COPY version ./
CMD ["python3", "-m", "http.server", "8080"]
