require('dotenv').config();
const path=require('path');
const express=require('express');
const bodyParser=require('body-parser');
const cors=require('cors');
const routes=require('./routes');

const app=express();
const PORT = process.env.PORT || 3000;
const NODE_ENV = process.env.NODE_ENV || 'development';

// CORS configuration
const corsOptions = {
  origin: NODE_ENV === 'production' 
    ? process.env.FRONTEND_URL || 'http://localhost'
    : ['http://localhost:5173', 'http://localhost:3000'],
  credentials: true,
  optionsSuccessStatus: 200
};

app.use(cors(corsOptions));
app.use(bodyParser.json());

// Health check endpoint — do not expose NODE_ENV in production
app.get('/health', (req, res) => {
  const payload = { status: 'ok' };
  if (NODE_ENV !== 'production') payload.environment = NODE_ENV;
  res.json(payload);
});

// API routes
app.use('/api', routes);

// Serve the built React frontend (single-dyno deployment)
const distDir = path.join(__dirname, '../../frontend/dist');
app.use(express.static(distDir));
app.get(/^\/(?!api\/|health$).*/, (req, res, next) => {
  res.sendFile(path.join(distDir, 'index.html'), err => err && next());
});

// 404 handler
app.use((req, res) => {
  res.status(404).json({ error: 'Route not found' });
});

// Error handler
app.use((err, req, res, next) => {
  console.error('Server error:', err);
  res.status(500).json({ error: 'Internal server error' });
});

// Start server
app.listen(PORT, () => {
  console.log(`Server running on port ${PORT}`);
  console.log(`Environment: ${NODE_ENV}`);
  console.log(`API: http://localhost:${PORT}/api`);
});