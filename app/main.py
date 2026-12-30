import uvicorn
from fastapi import FastAPI

app = FastAPI(title="temp-BE API")


@app.get("/health")
async def health():
    return {"status": "ok"}


if __name__ == "__main__":
    uvicorn.run("app.main:app", app_dir=".", port=8000, reload=True)
