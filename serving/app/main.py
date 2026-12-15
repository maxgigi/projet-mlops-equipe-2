import os
import tempfile
import joblib
import boto3
from botocore.config import Config
import numpy as np
import skops.io as sio
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from sklearn.datasets import fetch_california_housing
from sklearn.linear_model import Ridge
from sklearn.pipeline import Pipeline
from sklearn.preprocessing import StandardScaler

MODEL_NAME = os.getenv("MODEL_NAME", "housing-sklearn")
S3_ENDPOINT = os.getenv("S3_ENDPOINT", "http://rustfs.mlops.svc:9000")
S3_BUCKET = os.getenv("S3_BUCKET", "mlflow")
S3_KEY = os.getenv("S3_KEY", "")
AWS_ACCESS_KEY_ID = os.getenv("AWS_ACCESS_KEY_ID", "mlflow-access")
AWS_SECRET_ACCESS_KEY = os.getenv("AWS_SECRET_ACCESS_KEY", "")

app = FastAPI(title=f"MLOps Serving (ADR-008 Plan B) - {MODEL_NAME}")
model = None
model_source = "uninitialized"

class PredictRequest(BaseModel):
    instances: list[list[float]]

@app.on_event("startup")
def load_model():
    global model, model_source
    if S3_KEY:
        s3 = boto3.client(
            "s3",
            endpoint_url=S3_ENDPOINT,
            aws_access_key_id=AWS_ACCESS_KEY_ID,
            aws_secret_access_key=AWS_SECRET_ACCESS_KEY,
            region_name="us-east-1",
            config=Config(s3={"addressing_style": "path"}),
        )
        suffix = ".skops" if S3_KEY.endswith(".skops") else ".joblib"
        with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
            s3.download_file(S3_BUCKET, S3_KEY, tmp.name)
            if suffix == ".skops":
                trusted = sio.get_untrusted_types(file=tmp.name)
                model = sio.load(tmp.name, trusted=trusted)
            else:
                model = joblib.load(tmp.name)
            model_source = f"s3://{S3_BUCKET}/{S3_KEY}"
            return

    data = fetch_california_housing()
    pipe = Pipeline([("scaler", StandardScaler()), ("ridge", Ridge(alpha=1.0))])
    pipe.fit(data.data, data.target)
    model = pipe
    model_source = "builtin-california-housing-ridge"

@app.get("/healthz")
@app.get(f"/v1/models/{MODEL_NAME}")
def health():
    return {"name": MODEL_NAME, "ready": model is not None, "source": model_source}

@app.post(f"/v1/models/{MODEL_NAME}:predict")
def predict(req: PredictRequest):
    if model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    try:
        X = np.array(req.instances, dtype=float)
        preds = model.predict(X).tolist()
        return {"predictions": preds}
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))
