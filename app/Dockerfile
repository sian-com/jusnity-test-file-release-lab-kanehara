FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
# テスト環境の作業ディレクトリをまるごとイメージへ写している（除外の指定がない）
COPY . .

EXPOSE 8000
CMD ["python3", "main.py"]
