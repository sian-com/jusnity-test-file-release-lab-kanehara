FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
# 修正（アプリ層）：本番のイメージに入れるファイルを名指しする（許可リスト）。テスト用のファイルは入らない。
COPY main.py seed_members.json ./

# root 以外のユーザーで動かす
USER 10001:10001

EXPOSE 8000
CMD ["python3", "main.py"]
