const { initializeApp, getApps } = require("firebase-admin/app");
const { getAuth } = require("firebase-admin/auth");

// Initialize Firebase Admin if not already done
if (!getApps().length) {
  initializeApp();
}

async function setAdminClaim() {
  const userEmail = 'tony.bailey@gmail.com';
  
  try {
    // Get user by email
    const userRecord = await getAuth().getUserByEmail(userEmail);
    console.log('Found user:', userRecord.uid, userRecord.email);
    
    // Set custom claims
    await getAuth().setCustomUserClaims(userRecord.uid, {
      administrator: true
    });
    
    console.log(`✅ Successfully set administrator claim for ${userEmail}`);
    console.log('The user will need to refresh their token (log out and back in) for changes to take effect.');
    
  } catch (error) {
    console.error('❌ Error setting admin claim:', error);
  }
}

setAdminClaim();